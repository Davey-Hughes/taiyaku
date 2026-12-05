# Books with no series, PR 2: the scan rule — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A scan files a book under a series only where its directory holds several books or numbered ones; every other readable book becomes a work in no series, and no reading position, note, pin or progress row moves or is lost on the way.

**Architecture:** A new rule kind, `builtin-series`, takes seeded rule 1's place: `Engine::resolve` is handed the root's `Shape` (which directories hold a series, read from its `scan_entry` rows) and gives an entry the name of the directory holding it, or nothing. Derive admits an entry with no series, keys a series-less work by its path or by a rule's title scoped to the directory above its own, and finds its row again with `IS` comparisons. A migration swaps the seed where it is still as seeded and marks an edited rule 1 so the scan report and the rule list can name it.

**Tech Stack:** Rust (rusqlite over the bundled SQLite), `taiyaku-read`'s name parsing, TypeScript/React (vitest node, jsdom and browser projects).

**Spec:** `docs/superpowers/specs/2026-12-02-books-with-no-series-design.md` ("the design"): "The rule", "What the code does today", PR 2 in "Order and size", and "Left to the builder".

## Global Constraints

- **The rule, one for every library, no setting** (design, "The rule"): a directory holding several books, or numbered books, is a series directory, and its books are in a series named after it; a directory holding exactly one unnumbered book is that book's own directory and the book stands alone; a directory holding only directories, and a root, are never series directories; a directory named as a volume or a range belongs to the series above it.
- **Several books** counts readable book files the scan admits: a `scan_entry` whose format `taiyaku_read::Format::is_readable` and is not `dir`; a directory with pages and no entry beneath it (a directory of images); and a directory whose name reads a volume. A PDF, a fixed-layout EPUB, an unknown file or a container directory counts nothing.
- **Numbered** means the name reads a volume (`taiyaku_read::volume_number_marked`, the leading number included) or a chapter (`taiyaku_read::chapter_number`).
- **The leading number** is one to three ASCII digits at the very start of the name, then exactly `" - "` (space, hyphen, space), read only where the name ends in `.epub` (any case); a marker in the name wins over it.
- **The shape rule comes first and yields.** Every other rule that gives a series wins over it (a user's capture, a prefix rule's `set_series`, an edited rule 1). Its series counts as captured, never as a literal decision: it is a directory-reading rule for O89's reconcile whatever its `match_on` reads, and `series_was_captured` is true where it decided the series.
- **Seeded rule 4 gives a lone book a series only where a volume number is read** (by any rule). A lone book is one whose holding directory is no series directory, the root included. "Seeded" means the row's behaviour columns equal the seed's: `kind = 'regex'`, `pattern = '^(?<series>.+?)[ _-]+v'`, `match_on = 'name'`, `root_id` and every `set_*` NULL. An edited rule 4 is the user's and always wins.
- **Rule 1 as seeded** is the row `id = 1` with `kind = 'regex'`, `pattern = '^(?<series>[^/]+)/'`, `match_on = 'path'`, `enabled = 1`, `root_id` and every `set_*` NULL. Its `note` and `ordinal` do not count: they change nothing it does.
- **Keys.** A group with a series keys exactly as today. A series-less group keys `(None, None, Alone)` whether or not it has a volume: `Alone::Path(rel_path)`, or, where a rule captured a title, that title scoped by the `rel_path` of the directory above the entry's holding directory (`""` for a book directly under a root's top directory). The file's declared title groups nothing, as today. No root or library enters a key (unchanged: one `rel_path` in two roots is one work).
- **NULL compares with `IS`.** Every `series_id` comparison a series-less work must meet uses `IS` (`derive::held_work`'s three probes, `derive::fill::address_held`).
- **An emptied series is kept, hidden** (design, "Left to the builder"): derive never deletes a series row; `browse` already hides one holding no work, and its titles, tags and id return when a book does.
- **Nothing a reader saved moves or is lost** when a work leaves or joins a series, on any derive: `progress`, `note`, `book_pin`, `stamp_alias`, `truth_page`/`truth_box`/`truth_member`, `alignment`, `work_tag`, `collection_item` keep their `work_id`.
- **No file silently makes no work.** A series-less readable file always reaches `classify`, so it is a member or counted. A series-less directory that would not be a member is passed over uncounted, as `admit` passed it over before.
- **Words:** "directory", never "folder", in UI text, docs and comments. Exact UI words come from the owner's prototype round (Task 10); the plan's are proposals.
- **Comments say why** (`node scripts/check-comments.mjs`): no history, no measurements; a comment may point at a notes section or an O-number. Every comment a task makes false is fixed in that task (`rg -n 'seeded rule 1|first directory|rule 1'` over the files it touches). Set `scripts/comment-budget.json` to what the guard reports, per area.
- **Tests** assert per element (per work, series, row, field). Every new test is watched failing: hand-apply the defect or remove the feature it names, run it, see it FAIL, revert, `git diff --exit-code` on the file. Each task names its mutations; the report quotes each red line.
- **Rust gate (crates named by the task):** `cargo test -p <crate> --all-features -- --test-threads=8 >| <scratchpad>/<crate>.log 2>&1`, then `rg -a 'test result|panicked|error\[' <log>` (pass: every `test result: ok` with `0 failed`); `cargo fmt --all -- --check`, `cargo clippy -p <crate> --all-targets --all-features -- -D warnings` and `node scripts/check-comments.mjs` exit 0.
- **Web gate:** `web/node_modules` copied from the main checkout with `cp -a` (never a symlink); in `web/`: `./node_modules/.bin/vitest run --reporter=default --project node --project jsdom >| <scratchpad>/web.log 2>&1` (pass: a `Tests` line with no `failed`), `pnpm -C web run lint`, `pnpm -C web run typecheck`. A browser file runs alone with `--project browser`; read `/proc/loadavg` before believing a red one. Only Task 14 runs `scripts/check-all.sh`.
- **Shell:** zsh with noclobber (start a log with `>|`); absolute paths (`cd` is zoxide); never pipe a gate through `tail`. Scratch goes in the session scratchpad; evidence in `/home/davey/projects/taiyaku/.superpowers/sdd/books-no-series-2-evidence/`; a delete is its own call naming literal absolute paths.
- **Rebase, never merge:** `git fetch origin && git rebase origin/main` before each task and before the PR (another session's PR 5, content matching for loose chapters, also edits `derive.rs`); after a rebase that moved anything, rerun the taiyaku-library tests before starting. PR 1 (the library page) is on main before this PR opens: main's CI deploys to the NAS, and standalone books need its covers.
- **O-numbers:** O713 opens and closes for this change; O709–O712 open for the defects of 2026-12-02 that reproduce (Task 13); deferrals from this branch's reviews take O714, then O715, then whatever the controller assigns.
- **Commits** say what they hold and carry no AI attribution.

## Review Focus

1. **A book whose bytes change on the derive that takes it out of its series, or into one** (the first derive after the upgrade, over a one-shot re-downloaded since the last scan). Its content key changed and so did its series, so neither the address nor the key finds its row. Expected: it keeps its work and every reader row. Task 6's `a_book_leaving_its_series_while_its_bytes_change_keeps_its_work` and its joining mirror.
2. **A paused directory** (`derive::frozen_entries`, O320). Expected: its shape is read from all its `scan_entry` rows, as a live one's, and a one-shot in it stands alone and keeps its work on the first derive after the upgrade. Task 5's `a_one_shot_in_a_paused_directory_stands_alone_and_keeps_its_work`.
3. **A root that is itself one volume or one book** (O246's Kids at a volume directory; the root's own `""` entry). Expected: one work in no series, or a copy of the member another directory holds; never nothing. Task 5's `a_root_that_is_one_directory_of_images_is_one_work`.
4. **An edited rule 1 that still gives the first directory** (the user's own, kept). Expected: it wins, so no book stands alone, and the scan report and the rule list say which rule it is and why. Task 7's `an_edited_rule_1_still_wins_over_the_directory_rule`, Tasks 9 and 10.
5. **A translation in a numbered series directory beside one standing alone that a title rule names alike** (the ebook copy's Inferno: `The Divine Comedy (Anchor, Hollander)/1 - Inferno (…).epub` and `Inferno (Bantam, Mandelbaum)/Inferno (…).epub`, one work today). Expected: they part, as a book with a series and a volume keys by them; pinned by Task 5's `a_numbered_translation_parts_from_a_standalone_one_of_its_title` and put to the owner, with every such pair Task 12 finds, before merge.

---

## Choices this plan settles

| Question | Choice | Task |
|---|---|---|
| How the shape rule is expressed | A rule kind `builtin-series` in the `rule` table, so it sits where rule 1 sat, shows in the rule list and can be turned off; `Engine::resolve` takes the root's `Shape` as a parameter, so the compiler finds every caller | 3, 4 |
| Where the shape is read from | All of the root's `scan_entry` rows, in every caller (derive, preview, proposals' dry run), paused roots included | 3, 4, 5 |
| Chapters | A chapter number makes a book numbered, so every chapters directory keeps its series (anti-goal: no manga series comes apart) | 3 |
| Order of the shape rule | First: the migration gives it an ordinal below every other rule's | 7 |
| Where rule 1 was edited or disabled | Kept, marked by a new column `rule.kept_seed` (set by the migration, kept by an editor save since `replace_all` updates by id, not exported or imported) | 7 |
| The standalone key | `Alone::Path`, or a rule-captured title scoped by the directory above the book's own; a series-less entry's volume stays on its work row but not in its key, so two series-less `1 - …` books never share one | 5 |
| Finding a row across a series change | `held_work`'s two path probes (not the volume probe) match a row in the group's own series or in none, and, for a series-less group, in any series; the volume probe applies only to a group with a series and a volume | 6 |
| A series-less chapter-only entry | Counted in `unattached_chapter_dirs`; raises no proposal (a proposal's subject is a series row) | 5 |
| Content joins | A series-less group takes no part (as host, guest or follower): books are not fingerprinted, and a series-less volume had no work at all before | 5 |
| `held_by_rule` | True only where a series exists and came from a literal `set_series` | 5 |
| The preview's counts | `grouping` left-joins series; `series_merged` no longer counts a series emptied because its books stand alone | 8 |
| Deriving a copy of a real store | A new `taiyaku library derive [--db PATH]`: derive and raise with no walk and `Documents::Skip`, so a copy whose directories are elsewhere (the NAS's) or must not be walked (manga-test's) can be derived | 1 |

## Shapes shared across tasks

**`crates/taiyaku-library/src/rules/shape.rs`** (`pub mod shape;` in `rules.rs`; tests in `rules/shape/tests.rs`):

```rust
#[derive(Debug, Default)]
pub struct Shape { /* the series directories of one root, by rel_path */ }
impl Shape {
    /// One root's scan entries: (rel_path, format token, pages).
    pub fn of<'a>(entries: impl IntoIterator<Item = (&'a str, Option<&'a str>, Option<u32>)>) -> Self;
    pub fn read(conn: &Connection, root_id: i64) -> Result<Self, String>;
    /// The name of the series directory holding rel_path, or None.
    pub fn series_of(&self, rel_path: &str) -> Option<&str>;
}
/// rel_path's parent, then up past every directory whose name reads a volume; "" at the root.
pub fn holding_dir(rel_path: &str) -> &str;
/// The directory a series-less entry's captured title is scoped by: holding_dir's parent ("" above the top).
pub fn standalone_scope(rel_path: &str) -> &str;
```

**`rules`:** `RuleKind::BuiltinSeries` (token `"builtin-series"`); `Engine::resolve(&self, root: &Root, shape: &Shape, rel_path: &str) -> Resolved`; `fields_settable_by` answers `{Series}` for it; `pub struct KeptSeedRule { pub id: i64, pub position: usize, pub name: String, pub enabled: bool }` (position 1-based in `(ordinal, id)` order; name the note, else the pattern) and `pub fn kept_seed_rule(conn: &Connection) -> Result<Option<KeptSeedRule>, String>`.

**Migration `034_directory_series_rule.sql`** (the next free number at Task 7; re-check after each rebase), each statement with a why comment: add `rule.kept_seed INTEGER NOT NULL DEFAULT 0 CHECK (kept_seed IN (0, 1))`; set it to 1 on row 1 where row 1 exists and is not as seeded; delete row 1 where it is as seeded; insert `(ordinal = min(ordinal of the rows left, else 2) - 1, kind 'builtin-series', pattern '', match_on 'parent', note 'series from the directory holding the book, where it holds several books or numbered ones')`. `SCHEMA_VERSION` follows.

**Derive:** `type GroupKey = (Option<String>, Option<u64>, Option<Alone>)`; `Alone::Titled` gains the scope for a series-less entry (a variant or a field) and stays as today for an entry with a series; `Seen.series`, `Staged.series`, `Group.series` are `Option<String>`; `write_work` and `held_work` take `series_id: Option<i64>`. `DeriveReport::kept_seed_rule: Option<rules::KeptSeedRule>`.

**Report JSON** (`config_api::derive_report_json`): `"kept_seed_rule": {"id": 1, "position": 2, "name": "series from the first directory under the root", "enabled": true}` or `null`. **Rule JSON** (`config_api::rule_json`): each rule gains `"kept_seed": false` (true on the kept rule only).

## Pre-flight (controller, before Task 3)

- `git fetch origin && git rebase origin/main`; `ls crates/taiyaku-library/src/schema/` names the next free migration number; check whether PR 1 and PR 5 have merged and what they changed in `derive.rs`, `browse.rs` and `SeriesGrid.tsx`.
- Closed rulings this PR could reverse, read whole: O89, O95, O126–O128 (rule 1 and rule 4's layering), O246, O290, O296, O320 and O336 (paused roots), O64 and O431 (works in no series), and the library-browse spec §5.4 ("an unfiled work still has no series page … correct rather than a gap"). Grep `docs/status.md` and the derive and rules test doc comments for `seeded rule|first directory|unfiled|one-shot|oneshot|no series`. A closed row recording "a scanned work always has a series" as a decision goes to the owner as one batched question before Task 5; the recon found none.

## Lanes

Tasks 1 and 13 touch nothing the others touch and may run in a lane of their own (own worktree and `CARGO_TARGET_DIR`, reports to the main checkout by Bash, never `--amend`). Tasks 2 → 3 → 4 → 5 → 6 → 7 → 8 → 9 → 10 → 11 run in order (Task 3's numbered names need Task 2); 12 needs every task before it; 14 last.

---

### Task 1: `taiyaku library derive`: derive a store without walking it

~40 calls. **Files:** Modify `crates/taiyaku-cli/src/library.rs` (the subcommand list at `command`, a `derive` function beside `scan`, its usage text); Test: beside `scan`'s tests under `crates/taiyaku-cli/src/library/`.

**Interfaces (produces):** `taiyaku library derive [--db PATH]`: takes the derive lease as `scan` does (waiting, with the same line), runs `derive_watched` with `Documents::Skip` and the raise `scan` runs after it, prints `derive_summary`. Usage: `usage: taiyaku library derive [--db PATH]`. Unknown flags and positional arguments are refused as `scan` refuses them.

- [ ] **Step 1: Failing tests:** `derive_derives_what_a_scan_left_underived` (scan with `--no-derive`, then `derive`: the work, edition and member counts equal those of a `scan` of the same tree into a second store, per series title); `derive_reads_no_file_and_writes_none_under_a_root` (a root with `keeps_documents` on and a hand title set: after `derive`, no `.taiyaku/` under the root, and every file's mtime under it unchanged); `derive_refuses_a_path_argument`.
- [ ] **Step 2: Run** the CLI's library tests. Expected: FAIL (no such subcommand).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** them; Rust gate (taiyaku-cli).
- [ ] **Step 5: Mutations:** `Documents::Reconcile` in place of `Skip` (the second test); no raise after the derive (assert the open proposal count in the first test equals the scanned store's).
- [ ] **Step 6: Commit:** "taiyaku library derive derives a store without walking its directories".

### Task 2: A leading number is an EPUB's volume

~30 calls. **Files:** Modify `crates/taiyaku-read/src/naming.rs` (`volume_number_marked` and its doc; the scanner's only caller is `rules.rs`' `BuiltinVolume` arm); Test: `crates/taiyaku-read/src/naming/tests.rs`.

- [ ] **Step 1: Failing tests,** one assertion per name: `volume_number_marked` of `"1 - Dungeon Crawler Carl.epub"` is `Some(1.0)`; `"012 - X.EPUB"` `Some(12.0)`; `"0 - The Hobbit (Houghton Mifflin Harcourt).epub"` `Some(0.0)`; `"2 - The Complete Short Stories, Vol. 2 (Norton, Klinger).epub"` `Some(2.0)`; `"3 - Title v05.epub"` `Some(5.0)` (the marker wins); `None` for `"1000 - X.epub"`, `"2001 - A Space Odyssey.epub"`, `"1 - X.cbz"`, `"01 - Chapter.cbz"`, `"1 -X.epub"`, `"1- X.epub"`, `"1 - X"` (a directory's name), `"Book 1 - X.epub"`.
- [ ] **Step 2: Run** `cargo test -p taiyaku-read --all-features -- --test-threads=8 naming::`. Expected: the `Some` cases FAIL.
- [ ] **Step 3: Implement** in `volume_number_marked`: the marker scan first, then the leading number for a name ending `.epub`. Its doc says why EPUBs only (a comic's `01 - Chapter.cbz` must not turn into a volume).
- [ ] **Step 4: Run** it; Rust gate (taiyaku-read, taiyaku-library). An existing test whose expectation changes because an EPUB's leading number is now its volume is listed in the report with its old and new value.
- [ ] **Step 5: Mutations:** the extension check dropped (the `.cbz` cases); four digits allowed (`1000`, `2001`); the leading number before the marker (the `v05` case).
- [ ] **Step 6: Commit:** "Read an EPUB's leading number as its volume".

### Task 3: The shape of a root

~60 calls. **Files:** Create `crates/taiyaku-library/src/rules/shape.rs`, `crates/taiyaku-library/src/rules/shape/tests.rs`; Modify `crates/taiyaku-library/src/rules.rs` (module line).

**Interfaces (produces):** `Shape`, `holding_dir`, `standalone_scope` (Shapes above). Until Task 4 calls it, a non-`pub` item carries `#[cfg_attr(not(test), expect(dead_code, reason = "Task 4 calls it"))]`, which Task 4 removes.

- [ ] **Step 1: Failing tests,** each over a hand-built entry list (`Shape::of`), asserting `series_of` per entry:
  - `a_directory_of_two_books_is_a_series_directory`: `Pair/A.epub`, `Pair/B.epub` → `Some("Pair")` for both.
  - `a_directory_of_one_unnumbered_book_is_its_own`: `Look Back/Look Back (2022).cbz` → `None`.
  - `one_numbered_book_makes_a_series_directory`: `S/S - v01.cbz`; `T/1 - X.epub`; `U/U - c001.cbz` → each its directory.
  - `the_root_is_never_a_series_directory`: `A.epub`, `B.epub` at the top → `None`.
  - `a_directory_holding_only_directories_is_not_one`: `Author` (dir, pages 0), `Author/One` (dir, 0), `Author/One/One.epub`, `Author/Two` (dir, 0), `Author/Two/Two.epub` → `None` for every entry.
  - `a_volume_named_directory_belongs_to_the_series_above`: `S/S v01-05/S v01.cbz`, `S/S v01-05/S v02.cbz`, and `R/R - v01/c001` (images) → `"S"` and `"R"`.
  - `unreadable_files_do_not_count`: `Lone/Book.epub` (epub-reflow), `Lone/Book.pdf` (pdf), `Lone/Book (fixed).epub` (epub-fixed), `Lone/notes` (unknown) → `None`.
  - `a_directory_of_images_counts_as_a_book_and_a_container_does_not`: `S/A` (dir, 3 pages, nothing beneath), `S/B` (dir, 2 pages) → `"S"`; `Q/Book` (dir, 1 page, with `Q/Book/Book.epub` beneath) beside `Q/Other/Other.epub` → `Q` is no series directory.
  - `standalone_scope_is_the_directory_above_the_books_own`: `Homer/The Iliad (X)/The Iliad (X).epub` → `"Homer"`; `Look Back/Look Back.cbz` → `""`; `Book.epub` → `""`.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --all-features -- --test-threads=8 rules::shape::`. Expected: FAIL.
- [ ] **Step 3: Implement.** `Shape::of` is one pass over entries in `rel_path` order (a directory's descendants follow it), counting per directory its readable books and whether any is numbered; `read` selects `rel_path, format, pages` from `scan_entry` for the root in `rel_path` order. Doc comments state the rule in the design's words.
- [ ] **Step 4: Run** it; Rust gate (taiyaku-library).
- [ ] **Step 5: Mutations:** every directory counted as a book; the root not excluded; the volume-named skip dropped; the chapter number dropped from "numbered"; the readable check dropped.
- [ ] **Step 6: Commit:** "Read which directories of a root hold a series".

### Task 4: The directory rule in the engine

~110 calls. **Files:** Modify `crates/taiyaku-library/src/rules.rs` (`RuleKind` and its `FromStr`/`Display`, `Engine::resolve`, `fields_settable_by`, the O89 reconcile's comment), every caller of `resolve` (`derive.rs`: `admit`, `frozen_entries`' `chapter_only`; `preview.rs`: near misses and overrides; `proposals.rs`: the dry run), each building the root's shape once per root; `003_scanner.sql`'s kind comment stays (a shipped migration); `web/src/rules.ts` (`RULE_KINDS`, `ruleMechanism`: `builtin-series` sets `series`), and the rule form's handling of a builtin kind (find it with `rg -n "builtin-" web/src/RuleForm.tsx web/src/RuleEditor.tsx web/src/AcceptForm.tsx web/src/PreviewTabs.tsx`). Test: `crates/taiyaku-library/src/rules/tests.rs`, `web/tests/RuleForm.test.tsx` or its neighbour that covers kinds.

**Interfaces:** consumes Task 3's `Shape`; produces `RuleKind::BuiltinSeries` and the new `resolve` signature. The existing rules tests take `&Shape::default()` where they test no directory.

- [ ] **Step 1: Failing tests** (rules), each over `Engine::compile` of explicit rules with a `builtin-series` row first:
  - `the_directory_rule_names_a_series_directory_and_nothing_for_a_lone_book`: series and provenance per entry.
  - `a_later_rule_that_gives_a_series_wins_over_the_directory_rule`: a prefix rule with `set_series` over a lone book and over a series directory's book.
  - `a_qualifying_directory_keeps_its_qualifier_under_the_directory_rule`: `[Oshi no Ko] - Fan Translated/[Oshi no Ko] - v01.cbz` and `v02` with seeded rule 4 → `[Oshi no Ko] - Fan Translated`, provenance the directory rule; `Downloads/One Piece - v01.cbz` beside `Downloads/Naruto - v01.cbz` → `One Piece` and `Naruto`.
  - `the_directory_rules_series_counts_as_captured`: `series_was_captured` true where it decided.
  - `seeded_rule_four_gives_a_lone_book_a_series_only_with_a_volume`: `Ludwig von Mises/Human Action/Ludwig von Mises - Human Action.epub` → no series; `Alone - v01.cbz` at the top → `Alone`, volume 1; a prefix rule giving the lone Ludwig book a series before seeded rule 4 keeps it.
  - `an_edited_rule_four_gives_a_lone_book_its_series`: the same Ludwig entry under rule 4 with one character of its pattern changed → `Ludwig`.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --all-features -- --test-threads=8 rules::`. Expected: FAIL (no such kind).
- [ ] **Step 3: Implement.** Seeded rule 4's lone-book test runs after the loop, against the final volume: where the series' provenance is a seeded rule 4 row, the entry is lone and no volume was read, resolve again with that row skipped. Every caller passes its root's shape (`Shape::read` once per root, or `Shape::of` over rows it already read). Web: the kind appears in the form's kind list and is treated as the other builtins are (no pattern).
- [ ] **Step 4: Run** it, then the whole taiyaku-library suite (no expectation may change yet: no store holds the new kind); Rust gate (taiyaku-library, taiyaku-serve); web gate.
- [ ] **Step 5: Mutations:** the directory rule not directory-reading for O89 (the Oshi no Ko test); `series_was_captured` left false; the lone-book test dropped (Ludwig); the seeded check reading only `kind` (the edited rule 4 test).
- [ ] **Step 6: Commit:** "A rule kind that takes the series from the directory holding a book".

### Task 5: Derive makes a work of a book in no series

~140 calls. **Files:** Modify `crates/taiyaku-library/src/derive.rs` (`admit` and its doc, `read_input`'s second pass, `Seen`, `Seen::produces`' doc, `Staged`, `classify` (chapter-only branch, `held_by_rule`), `GroupKey`, `Alone`, `own_key`, `own_key_of`, `Group`, `place`, `derive_in` (the series rows and the early pass's `named_series`), `write_work` and `unchanged` (`series_id: Option<i64>`), `drop_held`'s message, `unattached_chapter_dirs`, `claimed_units`, `rel_paths_by_series`, every other `admit` caller (`rg -n 'admit\(' crates/taiyaku-library/src/derive.rs`)); `derive/fill.rs` (`early_writes`: a series-less group asks `address_held` with `None`); `derive/joins.rs` (the type through `origin`, `follow`, the ages map, held/stands; a series-less group takes no part). Test: `crates/taiyaku-library/src/derive/tests.rs` (beside the `translations` fixture), `derive/joins/tests.rs`.

**Interfaces:** consumes Tasks 3–4; produces the derive types in "Shapes". The tests here use a test helper `with_directory_rule(conn)` that does to a fresh store what the migration will do to an as-seeded one (delete row 1, insert the `builtin-series` row first); Task 7 deletes it.

- [ ] **Step 1: Failing tests,** each asserting per work its series (title or none), volume, edition keys and member paths, and the report fields named:
  - `a_book_alone_in_its_directory_is_a_work_in_no_series` (`Author/Book (Pub)/Book (Pub).epub`): one work, `series_id` NULL, no series row named `Author`.
  - `a_book_loose_at_the_top_of_a_root_makes_a_work` (`Book.epub` beside nothing): one work. (Today: none and no count.)
  - `standalone_books_of_one_declared_title_in_two_directories_are_two_works` (two EPUBs declaring `dc:title` "Poems" in `A/Poems/` and `B/Poems/`, no title rule): two works.
  - `a_title_rule_groups_standalone_translations_under_one_directory` (the `translations` fixture under the directory rule): one work, no series, editions `en` and `ko`, one member each.
  - `a_title_rule_does_not_group_standalone_books_under_two_directories` (`Rowling/Stone [en]/…` and `Tolkien/Stone [ko]/…` under the same title rule): two works.
  - `a_numbered_translation_parts_from_a_standalone_one_of_its_title` (Review Focus 5: `Dante/Comedy (H)/1 - Inferno (H).epub`, `2 - Purgatorio (H).epub`, and `Dante/Inferno (M)/Inferno (M).epub` under a rule titling both Inferno): the first is volume 1 of `Comedy (H)`, the last a work in no series.
  - `two_series_less_books_with_a_volume_are_two_works` (`1 - A.epub` and `1 - B.epub` at the top of two roots): two works, each volume 1.
  - `the_directories_above_standalone_books_are_counted_nowhere` (two authors, two book directories each): `suppressed` 0 and `unreadable.no_pages` 0.
  - `a_root_that_is_one_directory_of_images_is_one_work` (Review Focus 3): one work, no series.
  - `a_chapter_file_at_the_top_of_a_root_is_counted_and_raises_nothing`: `unattached_chapter_dirs` 1, no series row, no proposal.
  - `a_one_shot_in_a_paused_directory_stands_alone_and_keeps_its_work` (Review Focus 2): derived under the old rules, root paused, then the directory rule: the same work id, no series.
  - `a_series_less_volume_takes_no_part_in_a_join` (joins tests, with a `content_match` row at the bar between an image directory `v01` at the top of a root, which has no series, and `S/S - v01`): both stay where their names put them.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --all-features -- --test-threads=8 derive::`. Expected: the new tests FAIL.
- [ ] **Step 3: Implement.** `admit` keeps the series as an `Option`; in `read_input`'s second pass a series-less directory that does not produce `Produces::Member` is passed over before any count; `reconcile_series` runs for named series only; `held_by_rule` is true only where a series exists and no capture decided it. Fix every doc comment the change makes false (`admit`, `Seen`, `Seen::produces`, `nested_in_claim`, `GroupKey`, `classify`' `held_by_rule` line, the comment above `claimed_units`).
- [ ] **Step 4: Run** the taiyaku-library suite. An existing test whose expectation changes is a finding: list it with the reason in the report; the reason must be "a series-less entry now makes a work" and nothing else. Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** `admit` refusing a series-less entry; the scope dropped from a series-less title key; the title ignored for a series-less key; a series-less volume put back in the key; series-less containers counted; the joins exclusion dropped.
- [ ] **Step 6: Commit:** "Derive makes a work in no series of a book the rules file under none".

### Task 6: A work keeps its row and its readers' rows across a series change

~90 calls. **Files:** Modify `crates/taiyaku-library/src/derive.rs` (`held_work`: `IS` in all three probes, the volume probe only for a group with a series and a volume, the two path probes' series condition as in "Choices"), `derive/fill.rs` (`address_held`: `IS`, the same branch). Test: `derive/tests.rs`, `derive/fill/tests.rs`.

- [ ] **Step 1: Failing tests.** Each seeds a `progress` row, two notes (`seed_notes`), a pin (`book_pins::pin`) and a `stamp_alias` row on the work first, and asserts after the derive the same work id, its series, and each of those rows on that id, per row:
  - `a_standalone_book_whose_bytes_change_keeps_its_work` (a page added to a one-shot under the directory rule).
  - `a_book_leaving_its_series_keeps_its_work` (old rules, then the directory rule; bytes unchanged).
  - `a_book_leaving_its_series_while_its_bytes_change_keeps_its_work` (Review Focus 1).
  - `a_book_joining_a_series_while_its_bytes_change_keeps_its_work` (a second book arrives in its directory as its own bytes change).
  - `an_emptied_series_is_kept_hidden_with_its_titles_and_returns_with_a_book`: Look Back's series with a hand title and a tag; after the directory rule its row, title and tag stand, `browse`'s series listing omits it, `series_holding_no_work` counts it; a second book in the directory brings the work back into that series id.
  - fill: `an_early_pass_finds_a_standalone_book_at_its_address` (no second row written early).
- [ ] **Step 2: Run** the derive and fill tests. Expected: the bytes-change and early-pass tests FAIL; the plain leaving test may pass (the content key finds it), and then its mutation in Step 5 is its proof.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** them, then the whole taiyaku-library suite (the existing `seed_work_without_root` tests are the check that an imported work in no series is never taken); Rust gate (taiyaku-library).
- [ ] **Step 5: Mutations:** each probe back to `=` (one at a time); the "any series" arm dropped; the "or none" arm dropped; `write_work`'s `COALESCE(series_id_hand, ?1)` written as `COALESCE(?1, series_id)` (the plain leaving test); an emptied series deleted.
- [ ] **Step 6: Commit:** "A work keeps its row and what was read on it when it leaves or joins a series".

### Task 7: The migration swaps the seed

~140 calls; if the existing tests whose expectations change pass forty, stop after Step 3 and report the list (the controller may split the rest). **Files:** Create `crates/taiyaku-library/src/schema/034_directory_series_rule.sql`; Modify the migration list and `SCHEMA_VERSION`, `rules.rs` (`KeptSeedRule`, `kept_seed_rule`), `derive/tests.rs` (delete `with_directory_rule` and its calls), and every test whose expectation the new seeds change, in any crate. Test: `schema/tests.rs`, `rules/tests.rs`, `derive/tests.rs`.

- [ ] **Step 1: Failing tests:**
  - schema: `migration_34_replaces_rule_1_where_it_is_as_seeded` (rows after, in order: the directory rule with its note, then seeded 2, 3, 4 unchanged; `kept_seed` 0 everywhere); `…_replaces_rule_1_whose_note_and_ordinal_alone_changed`; `…_keeps_an_edited_rule_1_after_the_directory_rule` (pattern changed: kept, `kept_seed` 1, the directory rule's ordinal below its); `…_keeps_a_disabled_rule_1`; `…_adds_the_directory_rule_where_rule_1_is_gone` (nothing marked); `an_editor_save_keeps_the_mark` (`replace_all` with the kept rule's text changed: still marked).
  - rules: `kept_seed_rule_names_the_kept_rule` (id, position, name, enabled) and `None` on a fresh store.
  - derive (the anti-goals, on a fresh store with the migration's seeds): `one_directory_deep_layouts_keep_every_series`: a tree of `Series/Series - v01.cbz` and `v02`, `[Oshi no Ko]/[Oshi no Ko] - v01 (2023).cbz` with `v02`, `[Oshi no Ko] - Fan Translated/[Oshi no Ko] - v01.cbz` with `v02`, `Death Note (Colored Council)/Death Note - v01 (Colored Council).cbz` with `v02`, `GTO - 14 Days in Shonan/GTO - v01.cbz` with `v02`, a chapters directory of three `c00N` files, `Hunter x Hunter - Kurapika/Hunter x Hunter - Kurapika's Memories - v01.cbz` alone, a volume directory with chapter subdirectories, and `Look Back/Look Back (2022).cbz`; derived once with the old seeds restored by hand and once with the new: per member path the same series title, volume and work, except Look Back, which stands alone. `rule_four_needs_a_volume_on_a_lone_book` (derive-level Ludwig). `a_directory_of_one_book_and_files_beside_it_is_that_books_own` (an EPUB, a PDF and a fixed-layout EPUB in one directory: one standalone work; two EPUBs: a series).
- [ ] **Step 2: Run** the schema, rules and derive tests. Expected: FAIL.
- [ ] **Step 3: Implement** the migration and `kept_seed_rule`; delete `with_directory_rule`.
- [ ] **Step 4: Run** every crate's tests (Rust gate for each crate). Each existing test whose expectation changes is listed in the report with its old and new value and the reason, which must be one of: a lone book now stands alone; the holding directory, not the first, now names the series; an EPUB's leading number is now its volume. A change for any other reason is a defect and goes back to the task that caused it. Fixtures whose point is a work in a series get a second book or a number rather than a weaker assertion.
- [ ] **Step 5: Mutations:** the as-seeded check ignoring `enabled` (the disabled case); the directory rule inserted at ordinal 1 (the edited case's order); the mark not set; the directory rule treated as a literal (`one_directory_deep_layouts_keep_every_series`, through the Fan Translated directory, and the joins suite, whose volumes a literal series would hold); rule 4's lone-book test dropped (Ludwig).
- [ ] **Step 6: Commit:** "The directory rule takes seeded rule 1's place where rule 1 is as seeded".

### Task 8: The preview counts books in no series

~50 calls. **Files:** Modify `crates/taiyaku-library/src/preview.rs` (`Placement`: `series_id: Option<i64>`, `series: Option<String>`; `grouping`: `LEFT JOIN series`; `diff`: series sets over the members with a series, `series_merged = (before − after) − emptied` floored at 0, where emptied is a series before none of whose members has a series after; `Impact`'s docs); `config_api.rs`' preview JSON if it carries a placement. Test: `crates/taiyaku-library/src/preview/tests.rs`.

- [ ] **Step 1: Failing tests:** `a_rule_that_makes_a_book_stand_alone_rehomes_it_and_orphans_nothing` (a prefix rule giving a lone book a series, previewed removed: `works_rehomed` 1, `works_orphaned` 0, `series_after` = `series_before` − 1, `series_merged` 0); `the_grouping_holds_a_work_in_no_series` (its placement, series `None`); `a_preview_and_a_real_save_produce_the_same_structure`' fixture gains a standalone book and still agrees.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --all-features -- --test-threads=8 preview::`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** it; Rust gate (taiyaku-library, taiyaku-serve).
- [ ] **Step 5: Mutations:** the inner join back (orphaned 1); emptied not subtracted (merged 1).
- [ ] **Step 6: Commit:** "The rule preview counts a book in no series as moved, not lost".

### Task 9: The scan report and the rule list name a kept rule 1

~60 calls. **Files:** Modify `crates/taiyaku-library/src/derive.rs` (`DeriveReport::kept_seed_rule`, set from `rules::kept_seed_rule` on every derive), `crates/taiyaku-serve/src/config_api.rs` (`derive_report_json`, `rule_json`'s `kept_seed`), `crates/taiyaku-cli/src/library.rs` (`derive_summary`: one line when set, in the words Task 10 settles; until then Task 10's proposal). Test: `derive/tests.rs`, the serve tests beside `derive_report_json`'s and the rules route's, the CLI's summary tests.

- [ ] **Step 1: Failing tests:** `a_derive_reports_the_kept_seed_rule` (a store migrated with an edited rule 1: the report's id, position, name, enabled; a fresh store: `None`); `an_edited_rule_1_still_wins_over_the_directory_rule` (Review Focus 4: the kept rule gives `Author` to `Author/Book/Book.epub`); serve: `the_scan_report_carries_the_kept_seed_rule` (the key and each field; `null` when none); `the_rule_list_marks_only_the_kept_seed_rule` (per rule); CLI: the summary line present and absent.
- [ ] **Step 2: Run** them. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** them; Rust gate (taiyaku-library, taiyaku-serve, taiyaku-cli); web typecheck after adding the types to `web/src/config.ts` (`DeriveReport`) and `web/src/rules.ts` (`Rule.kept_seed`).
- [ ] **Step 5: Mutations:** the report field always `None`; `kept_seed` true on every rule; position counted from 0.
- [ ] **Step 6: Commit:** "The scan report and the rule list name a kept rule 1".

### Task 10: The words, tried by the owner (controller)

~60 calls plus the owner's rounds. **Files:** Modify `web/src/ScanReport.tsx` (a line when `kept_seed_rule` is set, beside the counts' notices), `web/src/RuleList.tsx` (a quiet line under the marked rule); Test: `web/tests/ScanReport.test.tsx`, `web/tests/RuleList.test.tsx`.

Proposed words (the owner's round settles them):

- Scan report, rule on: `Rule 2, “series from the first directory under the root”, is your own version of the seeded rule that took the series from the first directory under the root. The directory rule runs before it, and yours wins wherever it gives a series, so no book it matches stands alone.`
- Scan report, rule off: `Rule 2, “series from the first directory under the root”, is your own version of the seeded rule that took the series from the first directory under the root. It is off, so the directory rule alone decides which books stand alone.`
- Rule list, under the rule: `Your version of a seeded rule. The directory rule runs before it, and this rule wins wherever it gives a series.`
- The directory rule's own note (seeded by Task 7): `series from the directory holding the book, where it holds several books or numbered ones`.

- [ ] **Step 1: Build the prototype** and serve it by the recipe in memory "UI work: prototype on a live server": a scratch store over a small tree in the session scratchpad (an author directory of two book directories, a series directory of two numbered EPUBs, a one-shot), migrated from a store whose rule 1 was edited before the branch build opened it; `ss -lptn 'sport = :4399'` free first. The controller starts the server. Scan once.
- [ ] **Step 2: The owner tries it:** the rule list (the directory rule, the kept rule and its line), a scan's report, and the rule turned off and on. Each round's words go in `.superpowers/sdd/progress.md`.
- [ ] **Step 3: Tests with the approved words,** per element: the report line present with the rule's position and name, in both variants, and absent when `kept_seed_rule` is `null`; the list line under the marked rule and under no other. Mutations: the line on every rule; the off variant shown for an enabled rule. Task 9's CLI line takes the approved words.
- [ ] **Step 4: Web gate; commit:** "The scan report and the rule list say why a kept rule 1 wins, in the owner's words".

### Task 11: Every changed sentence

~40 calls. **Files:** the live text this branch made false, from `rg -n -i 'seeded rule 1|rule 1|first directory|no series|unfiled|passed over in silence' crates web/src README.md` (read every hit): code comments not already fixed (`scan.rs` near "a nameless top entry no seeded rule", `preview.rs`' doc naming migration 3's rule 1, `corpus.rs`' "bare seeded rules", `PreviewTabs.tsx`' header comment, `SeriesGrid.tsx`' "an unfiled work" if PR 1 left it), `README.md`'s rules and library text (a short paragraph: how a series is recognised, and that a book alone in its directory stands alone). Dated specs and plans, shipped migrations and closed rows stay as written.

- [ ] **Step 1:** the sweep and the edits.
- [ ] **Step 2:** `node scripts/check-comments.mjs`; Rust and web gates for what changed.
- [ ] **Step 3: Commit:** "Say how a scan recognises a series wherever the text said the first directory".

### Task 12: Real material, before the merge

~120 calls; subagent with the controller for the owner's parts. Evidence: `…/books-no-series-2-evidence/real-material/`. Two builds: `before` is `origin/main` with Task 1's commit cherry-picked (main's derive plus `library derive`), built in a scratch worktree; `after` is HEAD. Copies live in the implementer's scratchpad; nothing is ever opened in place.

- [ ] **Step 1: The copies.** manga-test: check no process holds `/home/davey/temp/manga-test/library.db` (`fuser`; if one does, stop and ask), then `cp` its `library.db`, `-wal` and `-shm` together into the scratchpad and open only the copy. ln.db and clean.db: `sqlite3 <src> ".backup <dest>"` from `/home/davey/temp/ebook-check/scratch-dbs/`. The NAS: the controller asks the owner for a backup from the web UI's Backup tab (never the live server); a downloaded file goes in a new empty directory and is checked with `sqlite3 <file> 'PRAGMA integrity_check'` before use. Each copy is copied again, so every store has a `before` and an `after` copy of one original.
- [ ] **Step 2: Predict before the run,** in `prediction.md`, committed to the evidence directory before Step 3. From each copy's `scan_entry` by SQL written from the design's words, not from `Shape`'s code: every directory holding exactly one unnumbered readable book (the works that will stand alone), and every series whose name will change. Named expectations: in manga-test, Look Back, Sayonara Eri, Bisque Doll de Chu and Uzumaki (Deluxe Edition 3-in-1) stand alone and every other series keeps its name and volumes; in Light Novels, Royal Academy Stories stands alone; in clean.db, every book in its own directory stands alone, the numbered directories (Space Odyssey, The Lord of the Rings, In Search of Lost Time, the three Complete Greek Tragedies directories as one series) are series, and each title-rule translation pair is listed with "groups" or "parts" (Review Focus 5). For the NAS copy, rule 1's row as it stands, so which case it is in (as seeded, edited, disabled, gone).
- [ ] **Step 3: Run.** `before` build: `taiyaku library derive --db <copy>` on each `before` copy; `after` build: the same on each `after` copy (the migration runs as it opens). Save both summaries.
- [ ] **Step 4: Compare,** by SQL over the two copies (`ATTACH`), into `compare.md`: per member path, its series title, volume, work id and edition key before and after, every difference listed; per reader table named in Global Constraints, every row's `work_id` before and after (both directions of `EXCEPT` empty); no work id gone (`emptied_works` 0 in the `after` summary, else each one explained); entries that made no work before and one now, listed; `kept_seed` and the directory rule's position in each `after` copy. Every difference from `prediction.md` explained in `findings.md`; a defect goes back to its task.
- [ ] **Step 5: The owner rules** (through the controller) on every pair that parts (Review Focus 5) and on any series whose name changed, before merge.
- [ ] **Step 6: Clean up.** Delete the copies in one call naming their literal paths; `find /home/davey/temp/manga-test -newer <marker>` prints nothing (marker touched before Step 1).

### Task 13: The four defects of 2026-12-02, reproduced or dropped

~80 calls; independent of Tasks 2–12. Evidence: `…/books-no-series-2-evidence/defects/`, one file per defect: the steps, what was seen, what was expected, the code by symbol. The scratch store of 2026-12-02 (`/home/davey/temp/ebook-check/scratch-dbs/library.db`) is evidence only: copy it with `.backup` before reading it with anything but `sqlite3 -readonly`. Each reproduction is a test run and not committed, or a scratch derive with `library derive` on a copy; one that does not reproduce on this branch is dropped and its file says so.

- [ ] **O709:** rules applied after a scan leave a stale `raw` edition holding the same file as the new key, and `raw` stays the hub (the store shows works such as `the-iliad` with editions `Fitzgerald, Lattimore, raw` and hub `raw`).
- [ ] **O710:** a rule edit that took one translation out of a series left that file in two works, though the preview said it would move.
- [ ] **O711:** the preview counts no merge inside one series and no kept edition.
- [ ] **O712:** the work routes answer no edition language (`GET /api/library/works/{slug}`'s editions).
- [ ] **Commit** the evidence files only: "Reproduce the defects found applying rules to a scanned library".

### Task 14: Docs, the whole gate and the mutation sweep

~80 calls. **Files:** `docs/status.md`, `docs/notes.md`, `docs/mutants-baseline.md`, `scripts/comment-budget.json`; the PR body file `/home/davey/projects/taiyaku/.superpowers/sdd/books-no-series-2-evidence/pr-body.md`.

- [ ] **Step 1: `docs/status.md` by the open-items ritual** (memory "Open items ritual"): opening and closing are five-part edits — the table row, the prose bullet, the count word at the head of "Open items", the "leaving N" sentence, the "What remains … N open items" line (its count word wraps: grep `^What remains:` and read the next line). Re-derive the counts with `grep -c '^| O[0-9]' docs/status.md` and `grep -c '^| O[0-9]* | \[x\]' docs/status.md`; every new row has exactly six `|`. Rows name code by symbol, never by line.
  - **O713, opened and closed:** a scanned book that is part of no series was filed under its first directory's series, and a book at a root's top whose name gave no series made no work and no count; closed by the directory rule, with its sites by symbol, its tests and Task 12's result in one sentence.
  - **O709–O712:** open rows for those Task 13 reproduced, each with its evidence file; a number whose defect did not reproduce stays unused and the PR body says so.
  - **O296:** read it; narrow it only if this branch changes one of the hand steps it lists, else leave it. **O246:** its first case (Kids at a volume directory) now makes a work; narrow it if Task 5's test shows it, saying what remains. **O290:** unchanged (two comics in one directory are a series directory, keyed as before); say nothing.
  - Deferrals from the reviews: O714, O715.
  - Test counts from the runs in Step 3, never by adding.
- [ ] **Step 2: `docs/notes.md`:** a section "Books with no series, PR 2: the scan rule (<date>)": the reasons in "Choices" the design does not hold, Task 12's comparison in a few lines, and the owner's rulings from Tasks 10 and 12.
- [ ] **Step 3: The whole gate.** `env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| <scratchpad>/gate.log 2>&1; echo "exit=$?" >> <scratchpad>/gate.log`, then `rg -a 'all green|FAIL|exit=' <scratchpad>/gate.log`. Expected: `exit=0` and the `all green` line, quoted in the report. Then the browser project whole.
- [ ] **Step 4: Mutants,** committed first: `flock /run/user/1000/taiyaku-mutants.lock sh -c 'while pgrep -x cargo-mutants >/dev/null; do sleep 30; done; exec scripts/mutants.sh --since main' >| <scratchpad>/mutants.log 2>&1`. Each survivor in this branch's code gets a test that kills it, or a line in the PR body saying why not; check the unviable count against what changed before believing a clean run; add the run's row to `docs/mutants-baseline.md`.
- [ ] **Step 5: The PR body file,** one paragraph a line, never hard-wrapped: what changed for a library (with Task 12's result for each copy), each new test's point, the watched failures, the migration's three cases and which one the NAS is in, that CI runs no browser project. Fewer figures: each is a claim the claim check verifies. Title in the repo's shape, short enough that it and ` (#N)` fit in 72 columns, e.g. `Books stand alone (opens and closes O713; opens O709–O712)`.
- [ ] **Step 6: Commit:** "Books with no series, PR 2: status, notes and counts".

## Finishing (controller)

1. Rebase on `origin/main` (range-diff, tree check, gate again if anything moved).
2. A whole-branch review over `origin/main..HEAD`, then a review of its fixes; grep each fixed finding's shape across the branch.
3. The pre-merge claim check over the rows, notes and PR body; after each correction, scoped to the correction commit plus the PR body.
4. Tell the owner the review ran and what it found, then open the PR through the gitea MCP with the body from `pr-body.md`. Merge only on the owner's word, by `forge-merge --dry-run <N>` then `forge-merge --yes <N>`.

## Spec coverage

| Design | Task |
|---|---|
| The rule: series directory, own directory, root, directories only, volume-named directory | 3, 4, 7 |
| Several books: readable files only | 3, 7 |
| Numbered: markers plus the EPUB leading number | 2, 3 |
| The shape rule in rule 1's place, later rules layering, rule 4 on a lone book | 4, 7 |
| Same-named series directories are one series | unchanged (`reconcile_series` by sort title); Task 12 checks the Greek Tragedies |
| Derive admits a book with no series; no file silently makes no work | 5 |
| `held_work`, `fill.rs`, grouping keys | 5, 6 |
| Preview counts | 8 |
| Edited or disabled rule 1: kept, named in the report and the rule list | 7, 9, 10 |
| An emptied series kept hidden | 6 |
| Standalone key, translations by a title rule | 5 |
| Anti-goals: reader rows, series one directory deep, equal titles, silent files | 5, 6, 7, 12 |
| PR 2's check against a copy of the NAS libraries' database | 12 |
