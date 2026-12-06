# Content matching PR 4a: copies — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

## Flags for the owner (pre-flight, `.superpowers/sdd/2026-11-22-content-copies/preflight.md`)

- **FLAG 1. A stamp would drop an admin's pick.** The ruling "Stamp remembers fingerprints" (2026-11-13; O240, `docs/status.md:1883`; `crates/taiyaku-serve/src/routes/tests.rs:10389`) forwards what a digest keys past a stamp. Spec §7 ends a pick when the file's bytes change, and a stamp changes them. **RULED by the owner 2026-11-22: a stamp moves the pick onto the new digest (forwarding).** Task 12 Step 4 builds `a_stamp_keeps_the_pick`.
- **FLAG 2. Retiring an edition deletes its page flags and credits.** O73 (`docs/status.md:1715`) and `crates/taiyaku-library/src/import.rs:989-995` leave an edition a scan no longer names standing; Spec §5 and §4 need such editions gone, or a spare is served. `page_flag` and `credit` cascade from `edition` (`schema/001_initial.sql:72`, `:151`); positions, notes and alignments are keyed by work and key and wait. **RULED by the owner 2026-11-22: retire and count (`retired_editions`); flags are not carried onto spares.** Task 8 builds that.

**Goal:** Copies of one volume under one key show as one edition holding the best copy, the rest kept as spares an admin sees and picks from, or as editions `raw-2`… where a library asks; a ranged name is its own book; and content makes copies of same-key volumes another spelling put in another series.

**Architecture:** A step in derive, `derive/copy_sets.rs`, runs between `grouped` and `joins::apply` (`derive.rs:734`): it sorts each (group, key)'s candidates into copies, merges sets a stored pair links across spellings, picks the shown copy (admin's pick, page height, page count, name), and hangs the rest as spares on the shown copy's candidates, so they travel wherever joins and follows move it. `write_work` writes spares to migration 034's `spare` table, never to `member`, so nothing that reads members can serve one. The parser reads ranges and parts; a range book is addressed by `work.volume_end`; an anchor naming a spare is read at the shown copy's page; picks and the per-library switch are admin acts that derive at once.

**Tech Stack:** Rust (rusqlite over the bundled SQLite 3.54.1), TypeScript/React (vitest node, jsdom and browser projects).

**Spec:** `docs/superpowers/specs/2026-11-22-content-matching-copies-design.md` ("Spec §N"), with PR 3's `2026-11-19-content-matching-volume-joins-design.md` and plan.

## Global Constraints

- **Derive's invariants** (`derive.rs:3-26`): the same files, rules, hand values, matches and picks give the same library; a second derive with nothing changed commits nothing; `preview::preview` shows copies and keeps none. Derive opens a file only to hash it once and, from Task 4, to measure a copy's page height once per digest; never in a frozen directory (O320).
- **No spare reaches a reader.** A spare is never a `member` row, never in a sidecar, a work document, an OPDS feed, a download, a cover, a progress or notes answer, or search; its path and digest go only to an administrator.
- **The pick reads no content pairs** (Spec §3): no match pass or switch moves it; §4 only widens the set it picks over.
- **The pick's input is "the files of each (series, volume, key)"**: the packs lane (`content-packs`) cuts packs before `copy_sets::pick` and hands it ordinary candidates; nothing in `copies.rs` may assume a candidate is a whole file.
- **The O314 lane** (`o314-series-as-they-finish`) adds `own_key` (`derive.rs:1188` there), which must equal `place`'s key; Task 11 adds the range's end to `GroupKey`. Whichever merges second passes `through` into `own_key` and keeps a test that `own_key` of every placed candidate equals its group's key.
- **Migration 034** (`033_root_scan_cuts.sql` is main's last), `SCHEMA_VERSION` 34. The packs lane adds one too: the second to merge renumbers and moves the schema-version test.
- **Hand wins** (owner, 2026-11-19) as PR 3 built it (`joins::held`): a held group never moves into another's set.
- **Routes**: a new route goes in `guarded_routes` (`routes.rs:2401`), `grant_postures` (`:2760`), `narrowing_postures` (`:3286`) and both route lists in `auth/tests.rs`, and refuses a reader through `session::administering_or_forbidden`; one that derives answers 409 while the job lock or the lease is held (`curation::split_match`, `curation.rs:667`).
- **An item a later task first calls**, when not `pub`, carries `#[cfg_attr(not(test), expect(dead_code, reason = "Task N calls it"))]`, which Task N removes.
- **Comments hold the why** (`node scripts/check-comments.mjs`); set `scripts/comment-budget.json` to what the guard reports.
- **Tests.** Assert per element (per work, edition, member, spare, field). Every fixture says what it separates. Every task hand-applies the mutations it names: apply, watch the named test FAIL, revert, `git diff --exit-code` on the file.
- **Rust gate (crates):** for each crate named, `cargo test -p <crate> --all-features -- --test-threads=8 >| <scratchpad>/<crate>.log 2>&1`, then `rg -a 'test result|panicked|error\[' <log>`: every `test result: ok` with `0 failed`; then `cargo fmt --all -- --check`, `cargo clippy -p <crate> --all-targets --all-features -- -D warnings`, `node scripts/check-comments.mjs`, each exit 0.
- **Web gate:** `web/node_modules` copied from the main checkout with `cp -a` (never a symlink); in `web/`: `./node_modules/.bin/vitest run --reporter=default --project node --project jsdom >| <scratchpad>/web.log 2>&1` (a `Tests` line with no `failed`, no `AssertionError`), `pnpm -C web run lint`, `pnpm -C web run typecheck`. Browser tests run alone with `--project browser` and a file filter; read `/proc/loadavg` before believing a red one. Only Task 21 runs `scripts/check-all.sh`.
- **Shell:** zsh with noclobber (start a log with `>|`), absolute paths (`cd` is zoxide), never pipe a gate through `tail`. Scratch in the session scratchpad; evidence in `/home/davey/projects/taiyaku/.superpowers/sdd/content-copies-evidence/`; a delete is its own call naming its literal absolute path. `/home/davey/temp/manga-test` is read only: scan a copy.
- **O-numbers:** new rows from O460. O338 narrowed, O402 unchanged, O401 settled by Task 21.
- **Commits** say what they hold and carry no AI attribution.

## Review Focus

1. **A spare served through an edition left standing**: the switch turned off again, a pick that renumbers `raw-2`/`raw-3`, a content copy's old edition. `import` keeps an edition a scan does not name (`import.rs:989-995`). Expected: no edition anywhere holds a file that is a spare; the rows on the gone key wait. Tests in Tasks 8, 13, 15.
2. **A copy whose height is unknown**: its directory is paused (O320), or no page header reads. Expected: while paused, the set keeps the copy its work shows now; once measured, the pick is made as for any new copy; a file whose headers read nothing (`height` NULL) leaves step 2 undecided for its set. Tests in Tasks 4 and 6.
3. **Chapters beside a volume file**, one volume and key (`Foo v03.cbz`, `Foo v03 c09.cbz`, `Foo v03 c10.cbz`), and **byte-identical chapter files**. Expected: two copies, the file and the chapters together, picked by §3; identical chapters are a member and a spare, so no page shows twice. Tests in Task 6.
4. **A name that looks like a range and is not**: `Series - v01 - 003`, `v03-01`, `Series v01 (2019-2020)`, `v01-c03`. Expected: volume as today, no range. Tests in Task 1, and Task 2 over every real name.
5. **A rule change that files a volume where its copy already is**, and an upgrade over a stitched edition with page flags. Expected: the moved work's rows end on the work that holds the file (a fold, as today, with the file a spare by name); flags on the second copy's pages are dropped, never moved onto the shown copy's. Tests in Tasks 8 and 10.

---

## Choices this plan settles

| Question | Choice | Task |
|---|---|---|
| Where a spare lives | Approach B: `spare` rows, one per path holding its bytes; in derive, `Candidate::spares` on the shown copy's candidates, so joins and follows carry them unchanged | 3, 6, 7 |
| A part | `taiyaku_read::part_number` on the file name, read in `classify` into `Candidate::part`; not a rules field. Spellings `part1`, `part 1`, `pt1`, `pt. 1`, `(1 of 3)` (O239's fixture names `part1`) | 1, 6 |
| A range | The built-in volume rule reads it; `Resolved::through`; any later rule that sets a volume clears it. Stored as `work.volume_end`; `GroupKey` gains its bits | 1, 11 |
| Range title, slug, order | "Volumes 1–3" (en dash, no leading zeros); slug `<series>-v01-03`; listed by `w.volume, w.volume_end IS NOT NULL, w.volume_end, w.id` | 11 |
| Page height | Median height over the pages whose image header reads; a copy of several files takes its largest file's; a margin of 3% (`HEIGHT_MARGIN = 0.03`): copies within 3% of the tallest stay in. Measured by derive for copies in sets of two or more lacking one, once per digest, through the header-only `imagesize` crate in `taiyaku-read` | 4, 6 |
| Why a copy is shown | Stored on `edition.shown_by`: `pick`, `height`, `pages`, `name`: the first step that put the shown copy ahead of the next | 3, 6 |
| A pick | `copy_pick` row per digest; the highest id wins; derive never deletes one | 3, 12 |
| Editions a derive no longer names whose files are spares | Retired after the write loop and counted (FLAG 2) | 8 |
| Fold evidence | A spare found by name or bytes counts as `superseded` evidence as a member does, so a rule change folds as today; a spare found by content never counts (Spec §4: rows stay on the old work) | 8, 15 |
| §4 name test | Fold each series name to its lowercase alphanumerics (`char::is_alphanumeric`, `to_lowercase`) | 14 |
| `key-N` | N from 2 in pick order, skipping every key the group and the stored work hold | 13 |

## Shapes shared across tasks

**Migration `034_copies.sql`** (first written here; each statement gets a why comment):

```sql
CREATE TABLE spare (
  id          INTEGER PRIMARY KEY,
  edition_id  INTEGER NOT NULL REFERENCES edition(id) ON DELETE CASCADE,
  sha256      TEXT NOT NULL,
  root_id     INTEGER REFERENCES root(id) ON DELETE SET NULL,
  path        TEXT NOT NULL,                 -- absolute, as member.path
  pages       INTEGER NOT NULL,
  how         TEXT NOT NULL CHECK (how IN ('name', 'bytes', 'content')),
  pair_id     INTEGER REFERENCES content_match(id) ON DELETE SET NULL,
  ordinal     INTEGER NOT NULL,              -- pick order among the edition's spares
  UNIQUE (edition_id, path)
);
CREATE INDEX spare_by_sha ON spare (sha256);
CREATE TABLE copy_pick (
  id         INTEGER PRIMARY KEY,
  sha256     TEXT NOT NULL UNIQUE,
  picked_by  INTEGER REFERENCES user(id) ON DELETE SET NULL,
  picked_at  TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE page_height (
  sha256      TEXT PRIMARY KEY NOT NULL,
  height      INTEGER,                       -- NULL: measured, and no header read
  measured_at TEXT NOT NULL DEFAULT (datetime('now'))
);
ALTER TABLE edition ADD COLUMN shown_by TEXT CHECK (shown_by IN ('pick', 'height', 'pages', 'name'));
ALTER TABLE work ADD COLUMN volume_end REAL;
ALTER TABLE library ADD COLUMN each_copy_an_edition INTEGER NOT NULL DEFAULT 0
  CHECK (each_copy_an_edition IN (0, 1));
```

**Work API** (`GET /api/library/works/{slug}`), for an administrator only: an edition with spares gains `"copies": [{"sha256": "…", "path": "…", "pages": 213, "height": 1600, "shown": true, "shown_by": "pages", "how": "name", "pair": null, "picked": false}, …]`, the shown copy's files first, then the spares by `ordinal` (`shown_by` only on the shown copy; a shown file's `how` is `content` where a pair joined its edition (`joined_by`), else `name`; `pair` is `{"id": 7, "score": 0.97}` only where `how` is `content` and that pair names the file's digest, else `null`, since every file a moving edition brings holds the pair that linked the set and a pair shown on a file it never scored would read as that file's score and offer a Split that did not join it); a reader's answer has no `copies` key. Every work card gains `"volume_end": 3` or `null`.

**Routes:** `POST /api/library/copies/{sha256}/pick` with `{"work": <slug>, "edition": <key>}`, and `DELETE` on the same path with no body; each answers 200 `{"derive": <derive_report_json>}`, 403 for a reader, 409 under the lock. The `POST` answers 404 unless that work holds that edition and `sha256` is its member's or one of its spares'; the `DELETE` 404 when no pick names `sha256`. `PATCH /api/library/libraries/{id}` accepts `"each_copy_an_edition": true|false` beside `match_by_content`, and derives at once when it changes.

**Derive report** (`DeriveReport`, and `config_api::derive_report_json` `:1488` in the same commit): `spares`, `copy_editions`, `ranged`, `retired_editions`; `merged` counts chapter and part files joining a page sequence only.

## Lanes

- **A** (own worktree and `CARGO_TARGET_DIR`): Task 1 → 2; Task 11 once Task 3 is merged into A.
- **B**: Task 3 → 4.
- **C**: Task 5 from main; Task 6 once Task 3 is merged into C; then 7 → 8 → 9 → 10.
- **D** (no code, after Task 2): Task 19, committed before Task 20 starts.
- **Main line**, A, B and C merged: 12 → 13 → 14 → 15 → 16 → 17 → 18 → 20 → 21.

Lanes never amend, merge with `git merge --no-ff`, run the touched crates' tests once on the merged tree, and resolve a `comment-budget.json` conflict by running the guard. A and C both edit `place` (`derive.rs:1791`): the range's bits go into the key line, the copies' change into the loop; keep both.

## Pre-flight (controller, before Task 6): done

`.superpowers/sdd/2026-11-22-content-copies/preflight.md`: the two flags above; the closed rows and fixtures this design changes, each accounted for; the fixtures Task 5 moves off stitching.

---
### Task 1: Ranges and parts in the parser

Lane A. ~70 calls. **Files:** Modify `crates/taiyaku-read/src/naming.rs` (beside `marked_number` `:216-262`), `naming/tests.rs`, `crates/taiyaku-read/src/lib.rs` (the `pub use naming::…` line `:23`); `crates/taiyaku-library/src/rules.rs` (`Resolved` `:258`, `set_number` `:331`, the `BuiltinVolume` arm `:489`), `rules/tests.rs`.

**Interfaces (produces):** `taiyaku_read::volume_range_marked(name: &str) -> Option<(f64, f64)>`: a marker `volume_number_marked` takes, a number, `-`, a strictly larger number, optional ASCII letters, then a non-alphanumeric or the end. `taiyaku_read::part_number(name: &str) -> Option<f64>`: `part`, `pt` or `pt.` starting a word, an optional space, a number; or `(N of M)`. `Resolved::through(&self) -> Option<f64>`: set by the built-in volume rule with a range; cleared by any later rule that sets the volume.

- [ ] **Step 1: Failing tests.** Naming: `a_range_reads_its_first_and_last_volume` (`Oshinoko v01-03` (1, 3); `Kobayashi v12-13s` (12, 13); `Kobayashi _v01-07A` (1, 7); `Kaguya-sama_Zunousen_color_v01-10b` (1, 10); `Oshinoko v06-07s fix` (6, 7)); Review Focus 4, `names_that_are_not_ranges` (`Oshinoko v13A`, `Foo v03-01`, `Foo v01-01`, `Series - v01 - 003`, `Series v01 (2019-2020)`, `Foo v01-c03`: each `None`, and `volume_number_marked` as before); `a_range_keeps_its_first_volume` (`volume_number_marked("Oshinoko v01-03") == Some(1.0)`); `a_part_reads_its_number` (`Foo v01 part1` 1, `Foo v01 part 2` 2, `Foo v01 pt3` 3, `Foo v01 pt. 4` 4, `Foo v01 (2 of 3)` 2); `a_part_starts_a_word` (`Counterpart 2`, `Rampart3`, `Foo apartment 3`: `None`). Rules: `the_builtin_volume_rule_reads_a_range` (volume 1, `through` 3); `a_later_rule_setting_the_volume_clears_the_range` (a regex capturing `volume` after the built-in: `through` `None`).
- [ ] **Step 2: Run** `cargo test -p taiyaku-read --all-features -- --test-threads=8 naming::` and `-p taiyaku-library … rules::`. Expected: FAIL.
- [ ] **Step 3: Implement.** Also an `#[ignore]`d `names_in_a_listing` in `naming/tests.rs`: reads the paths in the file `TAIYAKU_NAME_LISTING` names and writes to `TAIYAKU_NAME_REPORT` a TSV row per file name where `volume_range_marked` or `part_number` answers (name, volume, range, part). Task 2 runs it.
- [ ] **Step 4: Run** both; Rust gate (taiyaku-read, taiyaku-library).
- [ ] **Step 5: Mutations:** "larger" as `>=` (`Foo v01-01`); the word-start test on `pt` dropped (`Rampart3`); the clear on a later volume dropped.
- [ ] **Step 6: Commit:** "The parser reads a ranged volume name and a part of a volume".

### Task 2: Every real name through the parser, and the NAS's multi-file volumes

Lane A, after 1. ~40 calls plus the controller's answer. Evidence: `content-copies-evidence/names/` (gitignored; written, not committed).

- [ ] **Step 1: The test library.** `find /home/davey/temp/manga-test -mindepth 1 -printf '%P\n' >| …/names/manga-test.txt` (reads only).
- [ ] **Step 2: Ask before reading the NAS.** It is mounted read-write here (`/mnt/daveynet/nfs/media 1`, nfs4 `rw`, no read-only mount). Ask the controller, who asks the owner, for one of: a read-only mount; leave to list the manga share with `find … -printf '%P\n'`, which writes nothing; or a listing the owner takes. Nothing reads the NAS before the answer; Steps 3-4 run on the test library meanwhile.
- [ ] **Step 3: Run** `TAIYAKU_NAME_LISTING=<listing> TAIYAKU_NAME_REPORT=<tsv> cargo test -p taiyaku-read -- --ignored names_in_a_listing` per listing. Each row is a range or a part, or a finding (Check 4).
- [ ] **Step 4: Multi-file volumes** (Spec §1's part call). A scratch script lists each directory holding two or more files with one volume number by a marker and no chapter marker, and `multi-file-volumes.tsv` classes each group: copies (other releases), one volume in parts, or ranges, with the spelling. A part spelling `part_number` misses, or a misread range, goes back to Task 1 as a fix with its test before Task 6 merges; the controller hears every finding.

### Task 3: Migration 034 and the copies store

Lane B. ~90 calls. **Files:** Create `crates/taiyaku-library/src/schema/034_copies.sql` (Shapes), `crates/taiyaku-library/src/copies.rs`, `copies/tests.rs`; Modify `schema.rs` (`MIGRATIONS`, `SCHEMA_VERSION = 34`), `schema/tests.rs` (the schema-version test), `lib.rs` (`pub mod copies;`), `libraries.rs` (`Listed` `:26` gains `each_copy_an_edition` beside `match_by_content` `:38`, read at `:48`; a setter and getter beside `set_match_by_content` `:268` and `match_by_content_of` `:286`).

**Interfaces (produces), `taiyaku_library::copies`:** `pub fn put_pick(conn: &Connection, sha256: &str, by: Option<i64>, others: &[String]) -> Result<(), String>` (one transaction: deletes picks on `others`, replaces the row for `sha256` so its id is the newest); `pub fn drop_pick(conn: &Connection, sha256: &str) -> Result<bool, String>`; `pub fn picks(conn: &Connection) -> Result<BTreeMap<String, i64>, String>` (digest to id); `pub fn heights(conn: &Connection) -> Result<HashMap<String, Option<u32>>, String>`; `pub(crate) fn put_height(conn: &Connection, sha256: &str, height: Option<u32>) -> Result<(), String>`; `pub struct SpareRow { pub sha256: String, pub path: String, pub pages: u32, pub how: How, pub pair: Option<i64>, pub ordinal: u32 }`, `pub enum How { Name, Bytes, Content }`; `pub fn spares_of(conn: &Connection, work_id: i64) -> Result<BTreeMap<String, Vec<SpareRow>>, String>` (by edition key). `libraries::set_each_copy_an_edition(conn, id, on) -> Result<(), SwitchError>` and `each_copy_an_edition_of(conn, id) -> Result<Option<bool>, String>`.

- [ ] **Step 1: Failing tests:** `migration_34_adds_the_copies_tables_and_columns` (each table's columns and checks: a `how` of `other` refused, `each_copy_an_edition` 2 refused, a `spare` row gone with its edition); `a_pick_replaces_the_picks_on_its_set` (picks on A and B, `put_pick(C, others [A, B])`: only C, with the highest id); `a_second_pick_of_one_digest_is_the_newest`; `dropping_a_pick_that_is_not_there_answers_false`; `heights_read_back_null_and_value`; the switch's setter and getter beside `set_match_by_content`'s tests, an unknown id refused.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --all-features -- --test-threads=8 copies:: schema:: libraries::`. Expected: FAIL.
- [ ] **Step 3: Implement** (callers come in Tasks 4, 6, 12, 13: `put_height` carries the dead-code expect naming Task 4).
- [ ] **Step 4: Run** it; Rust gate (taiyaku-library, taiyaku-serve: `libraries_api`'s listing reads `Listed`).
- [ ] **Step 5: Mutations:** `put_pick` keeping the others' picks; `picks` ordered by digest instead of id.
- [ ] **Step 6: Commit:** "Migration 34: spares, picks, page heights, a range's end and the per-library copies switch".

### Task 4: Page heights

Lane B, after 3. ~90 calls. **Files:** Create `crates/taiyaku-read/src/page_height.rs`, `page_height/tests.rs`; Modify `crates/taiyaku-read/src/lib.rs`, `crates/taiyaku-read/Cargo.toml` (the `imagesize` crate: header-only, no codec, so the crate's rule of carrying no image codec (`Cargo.toml:24-27`) holds); `crates/taiyaku-library/src/derive.rs` (`measure_heights`, called from `grouped` after `place` `:1105`, inside `Step::Hashing`), `derive/tests.rs`.

**Interfaces:** `taiyaku_read::median_page_height(path: &Path, format: Format) -> Result<Option<u32>, String>`: the median height over the pages whose header reads, `None` when none does (each supported format, folder, zip, RAR where built). `derive::measure_heights(conn, groups: &BTreeMap<GroupKey, Group>, frozen: &HashSet<i64>, watch: &dyn Watch) -> Result<(), String>`: for each (group, key) holding two or more candidates without a chapter or part, or a chapter set beside one, each such file with no `page_height` row and not under a frozen directory is measured once and stored (`copies::put_height`, `put_height` loses its expect).

- [ ] **Step 0: The dependency.** `imagesize` must read the header of every page name `pages::is_page_name` (`pages.rs:112`) admits and pass `cargo deny check`. A format it cannot read is a page skipped, named in `progress.md`; a refusal by `cargo deny` stops the task and goes to the controller.
- [ ] **Step 1: Failing tests.** Read: `the_median_of_the_page_heights` (a cbz of pages 1600, 1600, 1200 high: 1600; a folder the same; a page whose header does not read is skipped; all unreadable: `None`); `no_page_body_is_decoded` (a page whose header reads and whose body is truncated still counts). Derive: `a_copy_is_measured_once` (two copies of v01: two `page_height` rows; a second derive opens neither, counted through the test `Watch` or a hashing counter as `a_derive_over_unchanged_files_writes_nothing` counts); `a_lone_volume_is_not_measured`; Review Focus 2, `a_frozen_directorys_copy_is_not_measured` (a paused root's copy gets no row); `measuring_runs_with_matching_off`; `a_preview_measures_and_keeps_nothing`.
- [ ] **Step 2: Run** `cargo test -p taiyaku-read … page_height` and `-p taiyaku-library … derive::`. Expected: FAIL.
- [ ] **Step 3: Implement.** `derive.rs`'s module doc names the second reason derive opens a file.
- [ ] **Step 4: Run**; Rust gate (taiyaku-read, taiyaku-library).
- [ ] **Step 5: Mutations:** mean for median; measuring under a frozen root; measuring a lone volume; re-measuring a measured digest.
- [ ] **Step 6: Commit:** "Derive measures the page height of each copy once".

### Task 5: Fixtures that stitch copies stand on chapters or documents

Lane C, from main; behaviour-neutral. ~100 calls. **Files:** the test files the probe names; expected at least `crates/taiyaku-library/src/browse/tests.rs` (`merged_edition_library` `:805-830`, eight callers), `stamp/tests.rs` (`TwoCopies` `:2413-2440`), `derive/tests.rs`.

- [ ] **Step 1: Find them.** In a scratch commit never kept, `place`'s `report.merged += 1` (`derive.rs:1884`) also prints `STITCH <thread name> <first path> <entry path>` to stderr when neither the entry nor the edition's first holds a chapter (a test thread carries its test's name; a line from another thread is traced by its paths); run `taiyaku-library`, `taiyaku-serve` and `taiyaku-cli` tests with `-- --nocapture --test-threads=8` into logs; collect the names; drop the commit; `git diff --exit-code main -- crates/`. Write the list to `content-copies-evidence/stitching-tests.txt`.
- [ ] **Step 2: Sort each test** into: (a) it needs a multi-member edition and copies were the way to make one: rename the files to chapters (`Series - v01 - c001`, `c002`) or parts, keeping pages and order; (b) it needs one archive listed twice in an edition (`TwoCopies`, the pre-deploy decisions on `at_nth`): build it from an imported `taiyaku.json` listing the archive twice (Spec §9); (c) it asserts stitching itself (`two_byte_identical_files_under_one_directory_stay_two_members`, `derive/tests.rs:7742`): leave it for Task 6 and list it.
- [ ] **Step 3: Run** each changed test on this branch's unchanged code: it passes, and each (a) and (b) test still fails with the defect its doc names hand-applied.
- [ ] **Step 4: Run** the probe again over the changed tests: only (c) tests print. Rust gate (taiyaku-library, taiyaku-serve, taiyaku-cli).
- [ ] **Step 5: Commit:** "Fixtures that needed a multi-member edition use chapters or a document, not two copies of a volume".

### Task 6: Copy sets and the pick

Lane C, after 5, with Task 3 merged in. ~130 calls; if it passes 120, the same-bytes change in `place` becomes Task 6b. **Files:** Create `crates/taiyaku-library/src/derive/copy_sets.rs`, `derive/copy_sets/tests.rs`; Modify `derive.rs`: `mod copy_sets;`; `Candidate` (`:1169`) gains `part: Option<f64>` (set in `classify` `:1671` from `taiyaku_read::part_number` of the file name) and `spares: Vec<Spare>`; `Group` (`:1241`) gains `shown_by: BTreeMap<String, ShownBy>`; `place` (`:1791`): two byte-identical entries under one root become a member and a `How::Bytes` spare, the first in walk order naming the place, and `merged` moves to `copies`; `derive_watched` (`:734`): `let groups = copy_sets::pick(conn, groups, &frozen, &mut report)?;` before `joins::apply`; `DeriveReport` gains `spares` and `merged`'s doc (`:465-480`) says what it counts now, and `config_api.rs`'s `derive_report_json` (`:1488`) gains `spares`.

**Interfaces (produces), private to `derive`:** `pub(super) struct Spare { pub candidate: Candidate, pub how: crate::copies::How, pub pair: Option<(i64, f64)> }`; `pub(super) enum ShownBy { Pick, Height, Pages, Name }`; `pub(super) fn pick(conn: &Connection, groups: BTreeMap<GroupKey, Group>, frozen: &HashSet<i64>, report: &mut DeriveReport) -> Result<BTreeMap<GroupKey, Group>, String>`; `pub(super) const HEIGHT_MARGIN: f64 = 0.03`.

**The pick (first written here):**
1. Within each (group, key), each candidate with no chapter and no part is a copy; the rest are together one copy, in page order (`in_page_order`, `:3588`).
2. One copy: nothing changes. Otherwise order the copies by, each step only among those the earlier ones left tied: (Task 12 adds the pick first); **height**, only when every copy's height is known: a copy's height is its largest file's, and the copies within `HEIGHT_MARGIN` of the tallest stay; **pages**, most first (summed); **name**, `natural_cmp` of the first file's `rel_path`.
3. A copy under a frozen directory whose height is unknown: the set keeps the copy whose digests are the edition's members now, if any (Review Focus 2).
4. The first copy keeps the edition; each other copy becomes a `Spare { how: Name }`, carrying its candidates' own `spares`, on the shown copy's first candidate, in order. `shown_by` is the step that separated the first two. `spares` counts them; `merged` counts the shown copy's files after its first.

- [ ] **Step 1: Failing tests** (Spec Checks 1; each fixture's copies differ in pages, height and name so each step's answer differs from the next's):
  - `two_copies_under_one_key_are_one_edition_and_a_spare`: `Foo v01.cbz` (3 pages) and `Foo v01b.cbz` (5): one member, `Foo v01b`, one spare; `report.spares == 1`, `merged == 0`. Mutation: copies left stitched.
  - `the_taller_copy_wins_past_the_margin` (1600 against 1500 high, the shorter with more pages) and `within_the_margin_more_pages_win` (1600 against 1580); `height_decides_only_when_every_copy_has_one`; `equal_copies_go_by_natural_name_order` (`v01` before `v01b`, `v2` before `v10`); `shown_by` asserted in each.
  - Review Focus 3, `a_volume_file_and_its_chapters_are_two_copies` and `byte_identical_chapters_are_a_member_and_a_spare`.
  - `parts_merge_like_chapters` (O239's names `Foo v01 part1`, `part2`, `part3` under two roots: one edition of three members in that order, no spare, `merged == 2`).
  - `two_byte_identical_files_under_one_directory_are_a_member_and_a_spare` replaces `derive/tests.rs:7742`'s (`Foo v01 again.cbz` the member).
  - Review Focus 2, `a_frozen_copy_of_unknown_height_keeps_the_shown_copy`.
  - `the_pick_does_not_depend_on_walk_order`: the same files under roots added in both orders give the same member and spares.
  - `the_scan_report_counts_spares_and_merges` (serve, `config_api/tests.rs` beside `:2699`).
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --all-features -- --test-threads=8 derive::`. Expected: the new tests FAIL; Task 5's (c) tests now fail and are the ones replaced here.
- [ ] **Step 3: Implement.** Spares are not written yet; `pick`'s output is read by the tests through `Group` (a `#[cfg(test)]` accessor) and through members.
- [ ] **Step 4: Run** it, `preview::` and `fold::`; Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** stitching restored; height ignoring the margin; height deciding with one copy unmeasured; pages fewest first; name by plain string order; the frozen hold dropped.
- [ ] **Step 6: Commit:** "Copies of one volume under one key are one edition: the best copy shown, the rest spares".

### Task 7: Spares in the store

Lane C, after 6. ~110 calls. **Files:** Modify `derive.rs`: `write_work` (`:2361`) writes the work's `spare` rows and each edition's `shown_by` beside `write_joined_by` (`:3677`); `unchanged` (`:2137`) reads both as changes; `Group::paths` (`:1256`) includes every spare's paths, so `held_work` (`:2937`) and `Placed` probe them (Spec §6); `frozen_entries` (`:1341`) holds a spare's digest under its root as a member's; `drop_held` (`:3408`) drops a spare entry's held reading; `derive/tests.rs`.

- [ ] **Step 1: Failing tests:** `spares_are_written_per_path_with_their_order` (three copies, one with a byte copy under a second root: rows per path, `how`, `ordinal`, `root_id`, `shown_by`); `a_second_derive_writes_nothing` (counted as `a_derive_over_unchanged_files_writes_nothing` counts); `a_new_better_copy_changes_the_shown_copy_and_keeps_the_work` (work id, slug and hub kept; the old member now a spare); `a_volume_less_work_whose_shown_copy_changes_keeps_its_id` (`Alone::Titled`); `a_paused_directorys_spare_stays_a_spare` (O320: a cancelled rescan leaves members and spares as they were); `a_spare_has_no_member_row_and_no_member_root`; `a_preview_shows_spares_and_keeps_none`; Spec §1, `a_spare_goes_where_its_edition_goes` (PR 3's join fixture with a spare under the raw: after the join and after a follow, the spare row is on the host's work under the moved key), `a_spare_casts_no_vote_in_a_follow` (a directory whose spares outnumber its shown copies follows by the shown copies alone) and `a_spare_takes_no_part` (`matches::participants` lists the shown copy only).
- [ ] **Step 2: Run** `cargo test -p taiyaku-library … derive::`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** it, `preview::`, `scan::`; Rust gate (taiyaku-library).
- [ ] **Step 5: Mutations:** `unchanged` ignoring spares; `Group::paths` without spares (the volume-less test); `frozen_entries` without spares.
- [ ] **Step 6: Commit:** "Derive writes each edition's spares, and finds a work again by them".

### Task 8: Retiring editions whose files became spares

Lane C, after 7. ~110 calls. Builds FLAG 2's recommendation unless the owner ruled otherwise. **Files:** Modify `derive.rs`: `retire` after the fold loop (`superseded` `:2772` and `fold::absorb`) and before `mark_missing`; `superseded`'s evidence (`digests_by_work` `:2658`) takes spares found by name or bytes; `fold.rs`'s `edition_map` (`:318`) maps an edition onto one holding its file as such a spare; `DeriveReport` `retired_editions` and `derive_report_json`'s key; `import.rs`'s comment at `:989-995` says what derive now retires and why; tests in `derive/tests.rs`, `fold/tests.rs`.

**Interfaces:** `fn retire(conn: &Connection, written: &BTreeSet<i64>, spares: &HashMap<String, i64>, report: &mut DeriveReport) -> Result<BTreeSet<i64>, String>`: removes each edition this derive did not write, on any work, every member of which is a spare this derive wrote (digest to its work); returns the works it left with no edition (Task 15 has `mark_missing` pass over them). It runs after the fold, so a work whose volume became a spare by name has already folded (Review Focus 5) and only content spares and `key-N` leftovers remain.

- [ ] **Step 1: Failing tests:** Review Focus 1, `an_edition_left_standing_on_a_spare_is_retired` (a store holding `raw` and `raw-2` where this derive makes `raw-2`'s file a spare of `raw`: `raw-2` gone, its position and note rows still on the work under `raw-2`, its alignment row kept, `retired_editions == 1`); `an_edition_holding_any_file_that_is_no_spare_stands` (`kept_editions` as before); Review Focus 5, `a_rule_that_files_a_volume_onto_its_copy_folds_the_old_work` (a rule moves series X's v01 into Y, which holds v01 under the same key: X's work folds into Y's, its position reads on Y's edition, no edition holds the spare); `the_upgrade_shape_is_not_retired` (one edition, same key, rewritten).
- [ ] **Step 2: Run** `cargo test -p taiyaku-library … derive:: fold::`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run**; Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** `retire` skipped (the first test); retiring an edition holding one non-spare file; content spares counted as fold evidence (Task 15's test, run there).
- [ ] **Step 6: Commit:** "Derive retires an edition whose files are now spares, and folds a work whose volume became a copy".

### Task 9: No route serves a spare

Lane C, after 8. ~80 calls. **Files:** `crates/taiyaku-serve/src/test_support.rs` (a router over a work with spares, beside `router_over_an_edition_merged_from_two_libraries` `:3486`: `Foo v01.cbz` 3 pages and `Foo v01b.cbz` 5, each page its own colour as `merged_page_colour` `:3468` draws, a `.cbz` byte copy of the spare under a second root of another library the reader holds); tests in `routes/tests.rs`, `opds/tests.rs`, `download/tests.rs`, `library_api/tests.rs`, `auth/tests.rs`.

- [ ] **Step 1: Tests** (Spec Checks 2), as a reader of both libraries, per route: every page and thumb of the edition is a shown-copy colour; the cover; OPDS feed and PSE stream; edition and per-member download (bytes of the shown copy only, `Content-Length` exact); progress and notes GETs (no `at` and no field naming the spare's digest); search; the work document (no spare path, digest or `copies` key); `/api/works` and the series listing (one work, one edition). Each fails with spares written as members (stitching restored) hand-applied.
- [ ] **Step 2: Run** `cargo test -p taiyaku-serve --all-features -- --test-threads=8` over those modules. Expected: PASS, and FAIL under the mutation.
- [ ] **Step 3: Rust gate** (taiyaku-serve). **Commit:** "Tests that no reader route serves or names a spare".

### Task 10: Anchors through spares, and the upgrade

Lane C, after 9. ~100 calls. **Files:** Modify `crates/taiyaku-library/src/state.rs` (`past_spares`, called before `resolve_position` `:170`), `fold.rs` (`:974`, positions only), `state/tests.rs`, `derive/tests.rs`, `scan/tests.rs`.

**Interfaces:** `pub(crate) fn past_spares(conn: &Connection, work_id: i64, key: &str, edition: &Edition, at: &MemberPage) -> Result<Option<MemberPage>, String>`: where `at` resolves in no member of the edition and its digest is one of the edition's spares, the member page at edition page `at.page`, clamped to the last page (through `Edition::locate`, `taiyaku-core/src/sidecar.rs:241`); else `None`. Anchors are never rewritten; notes are not translated (stale at their slot, Spec §6).

- [ ] **Step 1: Failing tests:** `a_position_on_a_spare_opens_its_page_on_the_shown_copy` (page 7 of the spare: slot of page 7; page 9 past a 6-page shown copy: the last slot); `a_note_on_a_spares_page_is_stale_at_its_slot`; `an_undone_pick_sends_the_anchor_back` (the file shown again: the anchor resolves exactly); Spec Checks 3, `a_stitched_store_upgrades_onto_its_works`: a derived store set by SQL into main 42b68c29's shape (v01 and v01b as members 0 and 1 of `raw`, no spare rows, a position and a note anchored on v01b page 5 at slot 228, a spread flag on edition page 230 and one on page 3), then derived: every work keeps its id, the position opens page 5 of the shown copy, the note is stale at 228, the flag on page 3 stands and none lands on another page (Review Focus 5); O244, `a_removal_counts_a_position_on_a_spare_as_its_read_does`.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library … state:: derive:: scan:: fold::`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run**; Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** `past_spares` applied to notes; no clamp; translating an anchor that resolves among members.
- [ ] **Step 6: Commit:** "A position on a spare opens the same page of the shown copy; a store of stitched copies upgrades onto its works".

### Task 11: Range books in derive

Lane A, after 2, with Task 3 merged in. ~110 calls. **Files:** Modify `derive.rs`: `GroupKey` (`:1140`) becomes `(String, Option<u64>, Option<u64>, Option<Alone>)` (series, volume bits, the range's end bits, alone); `Staged` and `Group` gain `through: Option<f64>`; `place`'s key (`:1870`); `held_work`'s address (`:2950` and its SQL: `volume_end IS ?`); `write_work` writes `work.volume_end`; `title_of` (`:3172`); `DeriveReport::ranged` and `derive_report_json`'s key; `derive/joins.rs` `follow`'s target (`:853`) keeps the group's `through`; `import.rs` `slug_base` (`:700`) takes `through`; `browse.rs` both orders (`:622`, `:1227`) and `WorkCard` (`:191`) `volume_end`; `web/src/library.ts` `WorkCard.volume_end?: number | null` and `volumeTag` (`web/src/VolumePanel.tsx:104`) drawing `v01–03`; tests in `derive/tests.rs`, `derive/joins/tests.rs` (its key helper `:144`), `browse/tests.rs`, `import/tests.rs`, `web/tests/Series.test.tsx`.

- [ ] **Step 1: Failing tests:** `a_ranged_file_is_its_own_book` (`Oshinoko v01.cbz` and `Oshinoko v01-03.cbz`, one key: two works, volume 1 untouched; the range's title "Volumes 1–3", slug `oshinoko-v01-03`, `volume_end` 3; `report.ranged == 1`); `two_files_of_one_range_and_key_are_copies`; `a_range_is_listed_after_its_first_volume` (range written first, so a smaller id: still after v01); `a_range_keeps_its_work_on_a_rescan` and `never_takes_its_first_volumes_work` (a store where the range was stitched into v01's work by main: v01's work keeps v01, the range gets a new work); `a_range_follows_its_directory_as_a_range` (PR 3's follow fixture with a range beside the volumes); `a_range_takes_part_in_matching` (`matches::participants` lists it); web: `volumeTag(1, 3)` reads `v01–03`, per tile.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library … derive:: browse:: import::` and the web file. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run**; Rust gate (taiyaku-library, taiyaku-serve); web gate.
- [ ] **Step 5: Mutations:** `through` left out of the key; `held_work` ignoring `volume_end` (the takes-its-first-volume test); the order without `volume_end`.
- [ ] **Step 6: Commit:** "A ranged name is its own book, titled by its range".

### Task 12: The admin's pick

Main line, A, B and C merged. ~110 calls. **Files:** Modify `derive/copy_sets.rs` (the pick's first step: the copy holding the digest of the newest `copy_pick` row among the set's, through `crate::copies::picks`; a pick no copy holds is ignored, never deleted); `crates/taiyaku-serve/src/curation.rs` (`pick_copy`, `unpick_copy`, after `undo_split` `:721`), `routes.rs` (one path, two methods, in the three tables), `auth/tests.rs` (both lists), `library_job.rs`'s doc (`:13-20`, the lock's takers); `crates/taiyaku-library/src/stamp.rs` only under FLAG 1's ruling; tests in `derive/copy_sets/tests.rs`, `curation/tests.rs`, `stamp/tests.rs`.

- [ ] **Step 1: Failing tests:** `a_pick_shows_its_copy` (`shown_by` `pick`); `of_two_picks_in_a_set_the_newer_wins`; `a_pick_survives_a_rescan` and `derive_never_deletes_a_pick`; `a_pick_stops_applying_when_its_file_is_replaced` (new bytes at the path; the row stays); serve: `showing_a_copy_derives_at_once` (answer's `derive`; the work's member is the picked file; the other copies' picks gone); `using_the_automatic_pick_derives_at_once`; 404 for an edition that work does not hold and for a digest that is neither its member's nor a spare's; 403 for a reader; `pick_answers_409_while_the_job_lock_is_held`; `every_route_declares_its_grant_posture` and the narrowing table cover the path.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library … derive::copy_sets::`, `-p taiyaku-serve … curation:: auth::`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: FLAG 1, as ruled.** Forwarding: `stamp::record_rows` (`stamp.rs:384`) moves a `copy_pick` row onto the new digest as it moves a held reading; test `a_stamp_keeps_the_pick`, mutation: the move dropped. Otherwise: `a_stamp_ends_the_pick`, which documents the ruling.
- [ ] **Step 5: Run**; Rust gate (taiyaku-library, taiyaku-serve). **Mutations:** the oldest pick winning; derive deleting a pick no copy holds (`derive_never_deletes_a_pick`); the admin check dropped; no derive in the handler; `put_pick` without `others`.
- [ ] **Step 6: Commit:** "An admin can show a chosen copy, or go back to the automatic pick".

### Task 13: Each copy its own edition

Main line, after 12. ~120 calls. **Files:** Modify `derive/copy_sets.rs` (after ordering: a copy is a spare only when every library reaching it, through any of its paths, also reaches the shown copy and has `each_copy_an_edition` off; otherwise its own edition, keyed per Choices, with its own candidates' kind and language; chapter and part files are never parted); `DeriveReport::copy_editions` and its key; `crates/taiyaku-serve/src/libraries_api.rs` (`library_change` `:406` reads the new key; `patch_library` `:437` stores it and derives at once when it changed, 409 under the lock; the listing `:165` names it); `library_job.rs`'s doc (`:13-20`) adds the switch's derive to the lock's takers; tests in `derive/copy_sets/tests.rs`, `libraries_api/tests.rs` (beside `:906-916`).

- [ ] **Step 1: Failing tests:** `the_switch_makes_each_copy_an_edition` (three copies: `raw`, `raw-2`, `raw-3` in pick order, each one member; `copy_editions == 2`; their pairs at the bar give `by = solver` alignments as PR 3's "already together" does); `a_key_the_work_holds_is_skipped` (a `raw-2` from a rule: the copy takes `raw-3`); the nested libraries of Spec §5 (best in `/Manga/Foo`: the Kids copy is `raw-2`; best in Kids: the `/Manga/Foo` copy is a spare); `chapter_files_split_across_libraries_still_merge` (O239's fixture: one edition of three parts, narrowed as before); Review Focus 1, `switching_off_turns_the_editions_back_into_spares` (no `raw-2` edition left, `retired_editions`, its position row waiting on `raw-2`) and `a_pick_that_renumbers_keys_leaves_no_old_key_standing`; `a_position_on_a_renumbered_key_keeps_its_slot` (Spec §5); serve: the PATCH stores, derives and answers the switch; a reader's PATCH 403; a non-boolean 400.
- [ ] **Step 2: Run**; Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run**; Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** the switch read from the shown copy's libraries only; a copy reached by a library not reaching the best kept a spare (the nested case); keys not skipping held ones.
- [ ] **Step 6: Commit:** "A library can show each copy of a volume as its own edition".

### Task 14: Copies found by content

Main line, after 13. ~130 calls; if it passes 120, the follow tally becomes Task 14b. **Files:** Modify `derive/copy_sets.rs` (`by_content`, between the in-group pick and the final one: a stored pair links two shown copies into one set when `v >= BAR`, it is not split, they share a key, their series fold equal, each is in a group with a volume, one library with matching on reaches both (`matches::reach`), and they are in different groups; the host by PR 3's rank (`derive/joins.rs`: `Rank` `:75`, `kind_rank` `:1025`, `ages` `:1063`, made `pub(super)`); a held group (`joins::held` `:1239`) never moves; the mover's shown copy and spares join the host's set, the moved file marked `How::Content` with its pair, and `joined_by` where it ends shown); `derive/joins.rs` (`apply` `:398` takes `&[copy_sets::Moved]` and `follow`'s tallies (`Tallies` `:793`, `origin` `:797`) count each); `derive.rs` passes them; tests in `derive/copy_sets/tests.rs`.

**Interfaces:** `pub(super) struct Moved { pub origin: (i64, String, String), pub from_series: String, pub to_series: String }` (origin as `joins::origin` gives it).

- [ ] **Step 1: Failing tests:** `a_copy_in_another_spelling_joins_its_copy` (`Kaguya-sama Zunousen` v05 and `Kaguya-sama_Zunousen` v05, one key, V 0.97: one work, one member, one `content` spare with the pair); `a_pair_whose_names_differ_stays_apart` (colour against black-and-white, V 0.95); `a_pair_under_the_bar_or_split_stays_apart` (0.8699; split); `no_library_reaching_both_keeps_them_apart`; `a_library_with_matching_off_reaching_only_the_mover_keeps_it_an_edition` (Spec §4, by §5's rule); `the_host_is_pr3s` (official over raw, older series, older work; one fixture each); `a_held_mover_stays`; `a_spelling_follows_its_moved_volume` (two more volumes of the mover's directory follow, by the tally); `the_pick_reads_no_pairs` (the set's shown copy is the one §3 picks whatever the pairs' scores); `the_outcome_does_not_depend_on_pair_order` (pairs stored in opposite orders: the same works, members and spares).
- [ ] **Step 2: Run** `cargo test -p taiyaku-library … derive::`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run**; Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** the name fold dropped; the series test inverted; the bar as `>`; the held check dropped; content copies left out of the tally.
- [ ] **Step 6: Commit:** "A copy another spelling filed in another series joins its copy by content".

### Task 15: Split, Undo and the mover's old work

Main line, after 14. ~90 calls. **Files:** Modify `crates/taiyaku-serve/src/curation.rs` `split_match` (`:667`): its 404 accepts a pair naming one of the edition's spares; `crates/taiyaku-library/src/matches.rs` `splits_for` (`:422`) and `marks` (`:521`) read spares; `derive.rs`: `mark_missing` (`:3526`) passes over the works `retire` emptied; tests in `curation/tests.rs`, `derive/copy_sets/tests.rs`.

- [ ] **Step 1: Failing tests:** `the_movers_old_work_keeps_its_rows` (a position and a note on the mover's work: after the move, its work id stands with no edition, in no listing, not marked missing, its rows on it; none on the host's work); `split_brings_the_file_and_its_rows_back` (same work id, slug, position and note); `undo_moves_it_again`; `split_of_a_spare_found_by_content` (the pair names a spare: 200, the spare goes back); content spares are no fold evidence (Task 8's mutation, run here).
- [ ] **Step 2: Run**; Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run**; Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** `superseded` folding an emptied work; `mark_missing` marking it; the spare check dropped from Split's 404.
- [ ] **Step 6: Commit:** "Split sends a content copy back with its readers' rows".

### Task 16: Copies in the work API

Main line, after 15. ~60 calls. **Files:** Modify `crates/taiyaku-serve/src/library_api.rs` `work` (`:334`, beside `with_marks` `:351`): the Shapes' `copies` for an administrator; `crates/taiyaku-library/src/copies.rs` (`copies_of(conn, work_id) -> Result<BTreeMap<String, Vec<CopyCard>>, String>`, heights and picks joined); `web/src/library.ts` (`EditionCard.copies?`).

- [ ] **Step 1: Failing tests:** `an_admin_sees_each_editions_copies_and_a_reader_sees_no_key` (per copy, per field; a reader's JSON has no `copies`); `a_content_spare_carries_its_pair_and_score`; `shown_by_names_the_step`; `an_edition_without_spares_has_no_copies_key`.
- [ ] **Step 2: Run**; FAIL. **Step 3: Implement.** **Step 4: Run**; Rust gate (taiyaku-serve, taiyaku-library); web typecheck.
- [ ] **Step 5: Mutations:** the `administers` check dropped; spares out of `ordinal` order.
- [ ] **Step 6: Commit:** "The work API tells an admin each edition's copies".

### Task 17: The UI as a prototype the owner tries

Main line, after 16. ~70 calls plus the owner's rounds. **Files:** `web/src/VolumePanel.tsx` (beside `MatchMarks` `:161-307`: each edition's copies, path, pages, height, which is shown and why, how found with score and Split, **Show this copy** and **Use the automatic pick**, each re-reading the series and the work); `web/src/copies.ts` (Create: `pickCopy(sha256, work, edition)`, `unpickCopy(sha256)`); `web/src/libraries.ts` (`:33`, `:40`, `:386-389`) and `web/src/LibraryPage.tsx` (beside the matching switch `:877-880`, `:1040-1060`): the switch; `web/src/ScanReport.tsx` (`:419`): spares, copies made editions, ranged names, retired editions.

- [ ] **Step 1: Build the prototype; the controller serves it** by the recipe in memory "UI work: prototype on a live server": a scratch store in the session scratchpad over a plain copy of `Raw/[Oshi no Ko]`, `Volumes/[Oshi no Ko]`, `Raw/Zelda no Densetsu - Twilight Princess` and `Volumes/The Legend of Zelda - Twilight Princess` from `/home/davey/temp/manga-test` (`du -sh` first; a marker touched before), PR 3's labels, a release build copied into the scratchpad, port 4399 checked free (else 4398). Never a subagent's server.
- [ ] **Step 2: The owner tries it**, told first what to look at (a copy list, the reason, a pick and back, the switch on a library and its `raw-2` with ⇄, the scan report's counts, a range book's tile) and that readers see none of the copy list. A spare's thumbnail: the owner decides here; if wanted, an admin route `GET /api/library/copies/{sha256}/thumb` in the three route tables, with Task 9's reader refusal test; if not, a status row. Each round's words and changes go in `.superpowers/sdd/progress.md`.
- [ ] **Step 3: Web gate, then commit** the approved state: "The copies list, the pick, the copies switch and the scan report's counts, as the owner tried them".

### Task 18: Hold the prototype with tests

Main line, after 17. ~100 calls. **Files:** `web/tests/Series.test.tsx`, `web/tests/Series.panel.browser.test.tsx`, `web/tests/LibraryPage.test.tsx`, `web/tests/ScanReport.test.tsx`, Create `web/tests/copies.test.ts`.

- [ ] **Step 1: Failing tests,** in the approved words, per element: the panel lists each copy with its own pages, height and reason, the shown one first; a reader's panel lists none; Show this copy sends `POST /api/library/copies/<sha>/pick` once with `{"work", "edition"}` of that edition, then reads the work again; Use the automatic pick sends `DELETE` once; a 409 shows the server's words and the button presses again; two presses inside one `act` send once (browser file, real clicks); the switch sends `each_copy_an_edition` once and redraws from the answer; each scan-report count by its label.
- [ ] **Step 2: Run** the files alone (`./node_modules/.bin/vitest run --reporter=default <files>`; the browser file with `--project browser`). Expected: FAIL where the prototype is wrong, else pass with Step 5's mutations shown.
- [ ] **Step 3: Fix** what they find; say what changed in `progress.md`.
- [ ] **Step 4: Run** the web gate and the browser file alone.
- [ ] **Step 5: Mutations:** the reader branch showing copies; the double-press guard removed; the re-read removed; the pick sent for the shown copy's digest instead of the pressed one.
- [ ] **Step 6: Commit:** "Tests that hold the copies list, the pick and the switch".

### Task 19: Real material: the prediction

Lane D, after Task 2; written before Task 20 starts. ~90 calls. Evidence: `/home/davey/projects/taiyaku/.superpowers/sdd/content-copies-evidence/real-material/`.

- [ ] **Step 1: The set.** PR 3's (`content-volume-joins-evidence/real-material/prediction-notes.md`, "Series covered"): every `Raw` series and its `Volumes` counterparts, the fan directory under `fan` by PR 3's rule (`…/run/rules-with-fan.json`).
- [ ] **Step 2: Measure independently of the branch:** for each file in a set of two or more under one key, its pages (`zipinfo -1` or `find`) and median page height (a scratch script reading image headers, run with `python3 -I` or ImageMagick's `identify`, never the branch's code).
- [ ] **Step 3: `prediction.tsv`**, one row per file: series, volume (and range end), key, copy set, shown or spare, the §3 step that decides and why, ranged book or not, takes part (joins or not, and V where PR 1's `scores.tsv` or PR 3's `compare.tsv` measured it), content copy (pair, host) or not. By name: Spec §3's awkward cases (Oshinoko v04/v04s, v01/v01b, Kobayashi v08/v08b), Kaguya `_v01_DC`, the `v06-07` packs, Zelda v1-v9 (PR 3's `prediction-notes.md:177-180`), the English colour directories, raw `[Oshi no Ko]` v1, v3, v4, v12, v13 and v6 (Spec §9). `prediction-notes.md` says the method and the time it was written.

### Task 20: Real material: the run

Main line, after 18 and 19. ~120 calls; Steps 5-6 become Task 20b if it passes 120. Evidence as Task 19.

- [ ] **Step 1: The copy.** `du -sh` first; a plain `cp -r` (never `-l`) of Task 19's directories into `/home/davey/temp/content-copies-check/library`; a marker touched before it.
- [ ] **Step 2: Main's store first** (Spec Checks 3): a release build of main 42b68c29 with its own `CARGO_TARGET_DIR`, a fresh store over the copy (Task 19's roots and rule), served on a free port; Scan; wait for both passes; through the API, as an account, a position on page 50 of the second copy of a stitched edition (Kaguya raw v19 + v19b) and a note on page 51; record every work id with its series and volume.
- [ ] **Step 3: The branch on that store.** Stop main's server by the PID `ss` names; serve the branch's release build on the same store (its migration backup made); Scan; wait for both passes; read `VmRSS` at the derive's peak and 30 s after.
- [ ] **Step 4: Compare.** From the store (`sqlite3` on the scratch store only), every file against `prediction.tsv` in `compare.tsv`; every difference explained in `findings.md` before merge; a defect goes back to its task. Every work id of Step 2 still names its work; the position opens page 50 of the shown copy; the note is stale.
- [ ] **Step 5: By hand:** a pick shows its copy and survives a rescan; the automatic pick restores it; the switch on gives `raw-2` with ⇄ to the matching page, and off again leaves no `raw-2`; a reader account sees no copy list and no spare's page.
- [ ] **Step 6: Clean up.** Stop the server by PID and check the port again; `find /home/davey/temp/manga-test -newer <marker>` prints nothing; delete the copy in its own call naming `/home/davey/temp/content-copies-check`.

### Task 21: Docs, the whole gate and the mutation sweep

Depends on every task. ~90 calls. **Files:** `docs/notes.md` (a section "Content matching PR 4a: copies (<date>)": Task 2's names and the NAS finding, Task 20's comparison and memory reading, the FLAG rulings, the Choices the spec does not hold); `docs/status.md`: O338 gains "*Narrowed on <date>, and left open.*" (copies no longer stitched; chapter-only directories remain, PR 5); O401 closes for scanned files, or narrows to a `taiyaku.json` listing one archive twice if a test shows that reaching `participants`; O402 untouched; rows from O460 for each deferral in `progress.md` (at least: readers switching between copies, if the owner wants it tracked; the spare thumbnail if deferred); a "since" sentence on O54, O89 and O239 (the ritual: closed prose stays); the test counts at both sites; `README.md`'s library section (copies, the pick, the switch, range books); every live sentence `rg -n 'end to end|stitch|copies under one label|one long edition|merges their members' docs README.md crates web/src` finds false (`docs/sidecar.md`, the docs of `derive.rs`, `import.rs`, `matches.rs`, `derive/joins.rs` `:1130-1134`); dated plans, specs and shipped migrations stay as written.

- [ ] **Step 1: The open-items sweep** (memory "Open items ritual"), then `rg -n 'O338|O401|O402' docs web/src crates` and read every hit. For O401 (Spec §9), two tests in `matches/tests.rs` settle the row: `no_scan_leaves_one_digest_in_two_members` over Task 6's fixtures, and whether an imported document holding an archive a scan also holds puts that digest in `participants` twice; O401 closes if not, narrows to that case if so.
- [ ] **Step 2: The whole gate.** `env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| <scratchpad>/gate.log 2>&1; echo "exit=$?" >> <scratchpad>/gate.log`, then `rg -a 'all green|FAIL|exit=' <scratchpad>/gate.log`. Expected: `exit=0` and the `all green` line, quoted. Then the browser project whole. Test counts from the runs, not by adding.
- [ ] **Step 3: Mutants**, committed first: `flock /run/user/1000/taiyaku-mutants.lock sh -c 'while pgrep -x cargo-mutants >/dev/null; do sleep 30; done; exec scripts/mutants.sh --since main' >| <scratchpad>/mutants.log 2>&1`. Each survivor in this branch's code gets a killing test or a PR-body line saying why not; check the unviable count against what changed; add the run's row to `docs/mutants-baseline.md`.
- [ ] **Step 4: Commit:** "Content matching PR 4a: notes, status and README for copies".
