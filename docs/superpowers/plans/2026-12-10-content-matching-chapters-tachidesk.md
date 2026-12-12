# Content matching PR 5c-2: Tachidesk's layout. Implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Tachidesk's download directory reads with no setting up: a seeded rule kind, `builtin-tachidesk`, makes every file under `mangas/<Source (LANG)>/<Title>/` a chapter of the series `<Title>`, numbered or not, gives it LANG's language where no other rule sets one, and leaves the `thumbnails` directory beside `mangas/` unread and counted (closes O800).

**Architecture:** A pure reader, `rules::tachidesk`, says whether a path is a layout chapter (its title and tag) or lies in a `thumbnails` directory, and the root's `Shape` records which directories hold a `mangas`. The engine's new kind sets the series as a capture, marks the file a chapter on `Resolved`, gives the tag's language where no other rule sets one, over the root's default, and marks a thumbnails entry left unread. Derive reads the mark wherever it asks whether an entry is a chapter, refuses an unread entry in `admit` and counts it. A migration seeds the rule after every rule; the scan report and the CLI print the count.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `taiyaku-cli`), SQLite through rusqlite, React/TypeScript (`web/`: the rule kinds, the scan report).

**Spec:** `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`: §2 (Tachidesk's layout), §1's numberless chapter, Delivery 3, "Calls made in this document" 2 and 9, "Checks that prove it". The calls already made are the 5c-1 plan's "5c-2, outlined" (`docs/superpowers/plans/2026-12-06-content-matching-chapters-entry.md:328-335`) and the owner's rulings 1 to 3 (`/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-06-content-chapters-5c/rulings.md`). 5a's measurement of the same material: `docs/notes.md`, "Content matching PR 5a: the chapters test (2026-12-02)".

## Where this runs

- Worktree `/home/davey/projects/taiyaku/.claude/worktrees/content-chapters-5c2`, branch `content-chapters-5c2`. BASE is the merge-base with `origin/main` the ledger records, moved by each rebase; the plan names no SHA for it. Never `--amend`; never push from a task.
- Ledger `/home/davey/projects/taiyaku/.superpowers/sdd/2026-12-10-content-chapters-5c2/progress.md`; briefs and reports beside it (a report's first line `STATUS: DONE` or `STATUS: BLOCKED: <why>`). EV is `/home/davey/.local/state/agents/taiyaku/content-chapters-5c2/evidence/`; BIG (library copies, stores, release builds) is `/home/davey/.local/state/agents/taiyaku/content-chapters-5c2/scratch/`.
- Cargo: `CARGO_TARGET_DIR=<worktree>/target`, `--test-threads=8` (`NEXTEST_TEST_THREADS=8`, `RUST_TEST_THREADS=8` for the gate). Use `git -C` and absolute paths (`cd` is zoxide); the shell is zsh with noclobber (start a log with `>|`), `grep` is a function (use `rg`), `find` is bfs. Long runs go into a log; read its summary lines; never pipe a gate through `tail`.
- Subagent-driven, `model: "opus"` on every Agent call, one implementer at a time. An implementer who finds an instruction here wrong reports it rather than repairing it.

## Pre-flight: names, closed decisions, real names

### What the outline names, on BASE

| Outline | On `529c28ea` |
| --- | --- |
| PR 2's `builtin-series` kind | `RuleKind::BuiltinSeries` (`rules.rs:155-161`, `FromStr` `:176`, `Display` `:192`); seeded by `schema/038_directory_series_rule.sql:39-44` |
| `web/src/rules.ts`, `RuleList.tsx` | `RULE_KINDS` (`rules.ts:25-31`) feeds the kind `<select>` in `RuleForm.tsx:117`; `ruleMechanism` (`rules.ts:460-482`) is the line `RuleList.tsx:215` draws. `RuleList.tsx` names no kind and does not change |
| `match_on` | `MatchOn` (`rules.rs:208`), read through `match_target` (`:838`); `builtin-series` ignores it and reads the `Shape` |
| `series_was_captured` | `Resolved`'s field (`rules.rs:291`), set at `:604-638`, read by `classify`'s `held_by_rule` (`derive.rs:2616`) |
| "rule 4" | seeded regex `^(?<series>.+?)[ _-]+v` on `name` (`003_scanner.sql:133`); `is_seeded_rule_four` (`rules.rs:658`) and the lone-book exception in `Engine::resolve` (`:486-509`) |
| a new `Resolved` flag | `Resolved` (`rules.rs:277-295`); a private field with an accessor has a precedent in `through`/`through()` |
| the derive predicate that decides a file is a chapter | `derive::is_loose` (`derive.rs:2457-2465`, `resolved.chapter.is_some()`). Four more sites ask the same with `resolved.chapter`: `Seen::produces` (`:2310`), `classify`'s `unless_held` (`:2524`), the early pass's `waiting_chapters` (`:1345`), and `Engine::reads_chapter` (`rules.rs:513`, read by `copies.rs:411`) |
| seeded rules' ordinals in migrations | literal 1 to 4 in `003_scanner.sql:129-133`; 038 inserts at rule 1's ordinal or below the lowest. No migration has seeded at the end; `rules::create` appends at the largest plus one (`NewRule`'s doc, `rules.rs:1065`) |
| the scan report's counters | `DeriveReport` (`derive.rs:186`; 5c-1's `chapters_in_entries` `:192`, `chapters_by_name` `:195`), on the wire in `config_api::derive_report_json` (`config_api.rs:1533`, destructured with no `..`), in the CLI's `derive_summary` (`library.rs:974`), on the page in `ScanReport.tsx`'s `DeriveSection` (`:405-445`) and `config.ts`'s `Derived` |
| PR 2's `Shape` | **It exists**: `crates/taiyaku-library/src/rules/shape.rs:39` (`pub struct Shape { series_dirs }`, `Shape::of` `:52`, `series_of` `:145`), handed to `Engine::resolve(&self, root, shape, rel_path)` (`rules.rs:486`) by derive, the preview and the proposals' dry run. PR 2 shipped nothing for a sibling directory: no skip, no `thumbnails` or `mangas` in the code. Task 1 adds it to `Shape`, which sees every scan entry of a root (a paused root's frozen ones, `derive::frozen_shape`) |

### Closed decisions this could reverse

Grepped in the 389 closed rows of `docs/status.md` and in the notes of books-no-series PR 2 and 5c-1, for: tachidesk, mangas, thumbnails, LANG, language, numberless, captur(e), series_was_captured, builtin, chapter entry. Hits that bear on this, and how the plan agrees:

- **O89** (a captured series loses no qualifier its directory adds): the layout's series is a capture read from a directory, so it counts as directory-reading for the reconcile, as `builtin-series` does (Task 2). The reconcile itself is not changed.
- **O713** (`builtin-series`, the `Shape`, seeded rule 4 needing a volume on a lone book): untouched. The layout is seeded after both; `Shape::series_of` is unchanged; the lone-book exception keys on rule 4's provenance, which only the layout's own paths lose.
- **O837** (one entry per series per set of libraries reaching its directory): layout chapters file under the same key every loose chapter does; nothing new keys an entry.
- **O92** (a root's exclude globs): still the general tool, and an excluded `thumbnails` never reaches derive. §2's "nobody has to" is this rule.
- **O315** (the root's Default language help, in the owner's words): the default applies "unless a rule says otherwise"; the tag is this rule's, so it wins over the default (owner, 2026-12-11; Call 3) and the help stays true.
- PR 2's notes: "a chapter number makes a book numbered", and the directory rule's series "counts as read from the directory, never as a literal decision": both kept; the layout's series is read the same way. The owner's 2026-11-19 "hand wins only by a literal `set_series`": the layout's series is a capture, so content may move it (§2).
- 5c-1: ruling 2 (copies wait for 5e), ruling 3 (one reading sequence per edition key), F9/O799 (a hand or ComicInfo number orders the entry, a rule capture does not), "a numberless chapter at the entry's end": all kept. Spec §1's "elsewhere a file with neither a volume nor a chapter stays its own book": only a layout path makes a numberless chapter.
- The other hits (O134, O138, O140: the reader's thumbnails; O80, O149, O160, O175, O364 on languages) concern other things.

No conflict found.

### The real names, simulated

The listings of `/home/davey/temp/manga-test/Tachidesk/` (the kept test library: names only, nothing written) and, for shapes the copy lacks, of the NAS's `/mnt/daveynet/nfs/media 1/Manga/Chapters/Tachidesk/` (read-only listing), were run through `taiyaku_read::chapter_number`, `volume_number_marked`, `read_chapter_name` (as `chapter_entry::place_of` maps it) and rule 4's regex, by a scratch program outside the repository.

- **manga-test:** `mangas/` holds 3 sources, 8 titles and 636 files, every one a CBZ exactly four names below the root (`mangas/<source>/<title>/<file>`); every source carries `(EN)`. `thumbnails/` holds 9 images and no directory, so the scan records **one entry, `thumbnails` itself**, a directory of 9 pages (page images are tallied, never entries). On BASE it is a book in no series, titled `thumbnails`.
- **What the rule changes there:** Dandadan's `www.mangakakalot.gg_(1r0n) f.cbz` and `www.mangakakalot.gg_(1r0n).cbz` read no chapter, so on BASE each is a work of its own in Dandadan; under the rule they are the entry's last two members. The thumbnails book goes. Every series is the title directory's name on BASE already (each title directory holds several numbered books, so `builtin-series` names it), and rule 4 reads no series from any of the 636 names. 51 names give a volume as well (MangaDex's `Vol.1 Ch.1`); no title directory holds a volume file of its own, so none joins a volume by name with matching off.

| Title (series) | Source | Files | Numberless | Naming a volume | Lowest to highest | Entry title |
| --- | --- | --- | --- | --- | --- | --- |
| RuriDragon | Comix (EN) | 156 | 0 | 0 | 0 to 51 | Chapters 0–51 |
| Witch Hat Atelier | Comix (EN) | 11 | 0 | 0 | 96 to 99 | Chapters 96–99 |
| Kobayashi-san Chi no Maid Dragon - Iruru wa Koi toka Wakarimasen! | MangaDex (EN) | 18 | 0 | 18 | 1 to 17 | Chapters 1–17 |
| Miss Kobayashi's Dragon Maid | MangaDex (EN) | 58 | 0 | 33 | 142 to 195 | Chapters 142–195 |
| Chainsaw Man | Mangakakalot (EN) | 57 | 0 | 0 | 176 to 232 | Chapters 176–232 |
| Dandadan | Mangakakalot (EN) | 168 | 2 | 0 | 0 to 246 | Chapters 0–246 |
| Sousou No Frieren | Mangakakalot (EN) | 30 | 0 | 0 | 118 to 147 | Chapters 118–147 |
| Spy X Family | Mangakakalot (EN) | 138 | 0 | 0 | 0.1 to 136 | Chapters 0.1–136 |

- **Shapes the outline did not foresee, and what the plan does with each:**
  - `thumbnails` is itself the entry: the rule leaves `<dir>/thumbnails` and anything beneath it unread (Call 7).
  - The NAS has a fourth source, `Comick (Unoriginal) (ALL)` (7 titles, 477 files): two parenthesised groups and the tag `ALL`. The last group is the tag, and `ALL` fills no language (Calls 2, 3).
  - On the NAS, rule 4 reads the series `Bufo Bufo Scans_Vol.15 Ch.61 - Fox` out of The Apothecary Diaries' `… - Fox vs Raccoon Dog_ A Game of Wits.cbz`: the case "rule 4 does not replace it" is for, and Task 2's test.
  - NAS titles with `_` for `:` (`Demon Slayer_ Kimetsu no Yaiba`), two titles of one work (that and `Kimetsu no Yaiba`), and a title of one chapter (`Robota and Pokota`): the series is the directory's name as written; two titles are two series until 5e's content links or a hand edit.
  - RuriDragon's VIZ names (`Chapter 8 - Volume 2 (1r0n)`) give no volume to `volume_number_marked`: nothing to do.
  - Not on disk in either listing, each given a test anyway: a source without a tag (not the layout, Call 2), a title with parentheses (taken whole), a file directly under a source (not the layout), a chapter saved as a directory of images and one holding image directories (Review Focus 3), entries below a file's level (claimed by a marked chapter directory), non-archive files (counted unreadable, as on BASE), `thumbnails` with subdirectories (all unread), `thumbnails` with no `mangas` beside it (a book, as on BASE), and a root that is `mangas` itself (not read: the rule sees paths below the root, and the deploy adds the Tachidesk directory).

### Not in this PR

- **O836** (NGNL "Chapter 2 - Eastern Union Arc" volumes read as chapter 2): not planned here; Davey decides whether to fold it in (the planner's report has the evidence).
- Copies of a chapter and O779 wait for 5e (ruling 2). O768's 18 Spy X Family extras stay extras in the entry.
- The Tachidesk directory's key, kind and language are the owner's, set on its row at deployment (§2; suggested `en-web`, `fan`, `en`), not in the build.

## Calls this plan makes

Owner, 2026-12-11: Calls 2 and 3 confirmed, with Call 3's order changed to another rule, then the tag, then the root's default; O836 goes in its own PR before the Manga import, not here.

1. **The rule reads the whole `rel_path` whatever its `match_on` says**, as `builtin-series` reads the `Shape`; the seed writes `path` so the rule list reads "builtin on path". It applies no `set_*` column (`kind_applies_set_columns` stays false for it).
2. **The layout:** a path of at least four names whose fourth name from the end is exactly `mangas` and whose third from the end, the source, ends in a tag: a space, `(`, one or more ASCII letters, digits or hyphens, `)` at its very end. The second from the end is the title; the last is the chapter, an archive or a directory. A source with no tag is not the layout, so a person's own `mangas/<genre>/<title>/` tree is read as BASE reads it.
3. **The language** is the tag lower-cased (`EN` is `en`, `PT-BR` is `pt-br`); `ALL`, in any case, Tachidesk's tag for a source of several languages, fills none. It fills only where no other rule set a language, and it wins over the root's default (another rule, then the tag, then the root; owner 2026-12-11, as spec §2's "where no rule set one" and O315's approved help say).
4. **The series** is the title directory's name as written, decided by the rule as a capture (`series_was_captured` true, so content may move it) and counted as directory-reading for O89. Seeded after every rule, it decides the series of every layout file over the directory rule and rule 4 while that order stands; an admin who drags it above rule 4 lets rule 4 decide again.
5. **The mark:** `Resolved::is_chapter()` is true where a rule read a chapter number or the layout marked the file. Every site that asks whether an entry is a chapter reads it; every site that reads the number reads `chapter`, which `builtin-chapter` still sets. The entry place comes from the file name, as 5c-1 has it.
6. **A layout chapter no rule numbers is always loose**: it goes to the entry's end even where its name gives a volume and no library matching by content reaches it (§4's call 9: "save an extra, range or numberless chapter, which goes where §6 lists it"). Without this a numberless `Vol.1.cbz` would be its own volume's chapter-free primary and join itself by name. A numbered layout chapter follows 5c-1's rule unchanged.
7. **The thumbnails:** an entry that is `<dir>/thumbnails` or lies beneath it, where the root's `Shape` knows `<dir>/mangas` from any entry at or below it, is left unread: `admit` refuses it before anything hashes or sizes it and counts it in `DeriveReport::tachidesk_thumbnails`. The `Shape` learns `mangas` from the chapters' own paths too, so a paused root's frozen entries, which may lack the directory's row, still give it. The rule preview's matched-files table lists the entry as matched by the rule.
8. **The seed:** after every rule (the largest ordinal plus one, 1 in an empty table), enabled, every root, no `set_*` column, not `kept_seed`.
9. **Words** (provisional until the owner gives others; ledger): the seed's note, the report's label "Tachidesk thumbnails left unread" and the CLI's ", N Tachidesk thumbnails left unread". The rule list's line comes from field names: "builtin on path → series, chapter, language".

## Storage: the Tachidesk rule's migration

New `crates/taiyaku-library/src/schema/043_tachidesk_rule.sql`. **Task 3 takes the next free number on the branch's base** (043 while main ends at 042): `MIGRATIONS` is one contiguous array as long as `SCHEMA_VERSION`, so a gap cannot be written. The rebase before the gate renumbers it to the coordinator's number (044 behind print-fix PR 2's 043, or 043 if the two swap), in one commit ("Before Task 3", Task 8 Step 0). Prose that is costly to change (notes, status, PR body, comments) says "the Tachidesk rule's migration", never its number.

```sql
-- Tachidesk's download layout, mangas/<source (LANG)>/<title>/<file>, read
-- wherever it sits under a root (the chapters design, §2): the title names
-- the series, every file is a chapter, LANG gives the language where no
-- other rule sets one, and thumbnails/ beside mangas/ is not read. Seeded,
-- so an admin can edit, move or turn it off. Last, so no seeded rule before
-- it, rule 4's series from a file name among them, decides a series this
-- layout names.
INSERT INTO rule (ordinal, kind, pattern, match_on, note)
SELECT coalesce(max(ordinal), 0) + 1, 'builtin-tachidesk', '', 'path',
       'Tachidesk''s layout: each file under mangas/<source (LANG)>/<title>/ is a chapter of <title>, in LANG where no other rule sets a language; thumbnails/ beside mangas/ is not read'
  FROM rule;
```

## Global Constraints

- Copies of a chapter wait for 5e (ruling 2): no chapter pair is read, every copy shows, one reading sequence per edition key (ruling 3). Nothing is placed in a volume by pages or numbers.
- New production code is clippy-pedantic-clean, `too_many_lines` excepted (the lint lane makes this blocking): `cargo clippy -p <crate> --lib --bins -- -W clippy::pedantic` on each touched crate into a log, and no warning whose span lies in a line `git diff -U0 BASE` adds.
- Doc links resolve in private items too: since #399 the doc step checks them (`scripts/check-all.sh`'s doc step), so a new `[`name`]` in any doc comment must name something in scope.
- Comments say why only (the reason, the invariant, what breaks); no history or measurements (project `AGENTS.md`). "Directory", never "folder", in code, UI words and docs.
- UI words are the owner's: Call 9's are provisional, never invented further.
- The migration's number lives only in its file name, the `MIGRATIONS` line, `SCHEMA_VERSION` and the schema tests' names and slices.
- O-numbers for rows this PR opens: O854 to O856 (coordinator). Release the unused in the ledger.
- Every behaviour test is watched failing with its named defect applied by hand, the failure quoted in the task report (memories "tests that pass against their own defect", "plans need executed fixtures"). A test marked "control (no defect)" pins a fixture or a row the behaviour tests vary; it is not a behaviour test and names no defect.
- CI never runs the web browser project: a task touching a `*.browser.test.tsx`, or a type one builds, runs it locally with `./node_modules/.bin/vitest run --project browser --reporter=default <files>` from `web/`.
- Nothing live changes on deploy: the live library holds no Tachidesk directory (the owner keeps it out until 5e). Task 6 Step 5 checks a copy of the live store for layout paths.

## Review Focus

1. **A source named with two groups and the tag `ALL`** (the NAS's `Comick (Unoriginal) (ALL)`): the title is read, no language is filled, and an edition mixing it with an `(EN)` source of the same title reads `en`. Task 1 `the_tag_is_the_last_parenthesised_group_and_all_names_no_language`; Task 4 `two_sources_of_one_title_share_its_entry`.
2. **A person's own `mangas/` tree with no tags** is read as BASE reads it: its volumes stay volumes. Task 1 `a_path_not_shaped_as_the_layout_is_not_read`; Task 4 `a_mangas_tree_without_source_tags_keeps_its_volumes`.
3. **A chapter saved as a directory of images** (Tachidesk's download without CBZ), and one holding image directories: one member of the entry each. Task 4 `a_layout_chapter_saved_as_a_directory_of_images_is_one_member`.
4. **A paused Tachidesk directory** whose `thumbnails` a derive under the old rules made a book: the next derive under the rule, still paused, leaves it unread: it is counted and no group writes the old book. The book itself stays, since derive retires no work whose file is still scanned and placed nowhere (`derive.rs:4320-4322`); Task 7 records it as a follow-up. Task 4 `a_paused_directorys_thumbnails_are_left_unread_from_its_chapters_paths`.
5. **A numberless layout chapter whose name gives a volume, matching off**: it goes to the entry's end, no volume work appears. Task 4 `a_numberless_layout_chapter_naming_a_volume_goes_to_the_entry_with_matching_off`.

---

## Files

| File | What changes | Task |
| --- | --- | --- |
| `crates/taiyaku-library/src/rules/tachidesk.rs` (new), `rules/tachidesk/tests.rs` (new); `rules/shape.rs`, `rules/shape/tests.rs`; `rules.rs` (module line beside `pub mod shape;`, `:1747`) | the layout reader; `Shape::holds_mangas` | 1 |
| `rules.rs` and `rules/tests.rs`; `preview.rs` (`rows_for`'s `decided_here`) and `preview/tests.rs`; `web/src/rules.ts`, `web/src/AcceptForm.tsx` (the comment at `:131-137`), `web/tests/rules.test.ts`, `web/tests/RuleForm.test.tsx` | the kind | 2 |
| `schema/043_tachidesk_rule.sql` (new; renumbered before the gate if the slot moves), `schema.rs`, `schema/tests.rs`; tests whose expectations the seed changes | the seed | 3 |
| `derive.rs`; `derive/tachidesk_tests.rs` (new, `#[cfg(test)] mod tachidesk_tests;` beside `mod chapter_tests;`); `derive/chapter_tests.rs` (helpers made `pub(super)`); `crates/taiyaku-serve/src/config_api.rs` (`derive_report_json`'s destructure and key) | derive reads the layout | 4 |
| `crates/taiyaku-serve/src/config_api/tests.rs`; `crates/taiyaku-cli/src/library.rs` and tests; `web/src/config.ts`, `web/src/ScanReport.tsx`, `web/tests/ScanReport.test.tsx`, `web/tests/support/derive.ts`, and the four tests that build a typed `Derived`: `RootRow.test.tsx:819`, `Config.browser.test.tsx:240`, `RemoveRoot.test.tsx:49`, `RuleEditor.test.tsx:104` | the count | 5 |
| `docs/notes.md`, `docs/status.md` | the record | 7 |

---

### Task 1: The layout, read from a path and a root's shape

Pure. ~70 calls.

**Files:** Create `rules/tachidesk.rs`, `rules/tachidesk/tests.rs`; Modify `rules.rs` (`pub(crate) mod tachidesk;`), `rules/shape.rs`, `rules/shape/tests.rs`.

**Interfaces (produces):**
- `pub(crate) struct LayoutChapter<'a> { pub title: &'a str, pub language: Option<String> }` (`Debug, PartialEq`).
- `pub(crate) fn chapter(rel_path: &str) -> Option<LayoutChapter<'_>>`: Calls 2 and 3.
- `pub(crate) fn thumbnails_dir(rel_path: &str) -> Option<&str>`: the directory holding the first name in `rel_path` that is exactly `thumbnails`, the last name included; `""` at the root.
- `Shape::holds_mangas(&self, dir: &str) -> bool`: whether any entry `Shape::of` saw is `<dir>/mangas` (`mangas` where `dir` is `""`) or lies beneath it; a new private `BTreeSet<String>` filled in `of` from every entry's names. Until Task 2 calls them, the `pub(crate)` items in `tachidesk` carry `#[cfg_attr(not(test), expect(dead_code, reason = "Task 2 calls it"))]`, which Task 2 removes; `Shape::holds_mangas` is public, so it needs none.

- [ ] **Step 1: Tests**, from the real names:
  - `a_chapter_under_a_source_and_title_reads_its_title_and_language`: `mangas/Comix (EN)/RuriDragon/MangaPlus_Chapter 10_ Put It to Use.cbz` → RuriDragon, `en`; `Chapters/Tachidesk/mangas/MangaDex (EN)/Miss Kobayashi's Dragon Maid/_a_nonymous_Ch.171 - Kobayashi and Exercise.cbz` (deeper under a root) → that title, `en`; `mangas/Mangakakalot (EN)/Dandadan/www.mangakakalot.gg_(1r0n).cbz` → Dandadan; `mangas/X (EN)/Oshi no Ko (Official)/c1.cbz` → the title with its parentheses. Defect: the title taken from the source.
  - `the_tag_is_the_last_parenthesised_group_and_all_names_no_language`: `mangas/Comick (Unoriginal) (ALL)/Jujutsu Kaisen/x.cbz` → Jujutsu Kaisen, no language; `(all)` likewise; `mangas/S (PT-BR)/T/x.cbz` → `pt-br`. Defects: the first group read as the tag (`unoriginal`); `ALL` filled as `all`.
  - `a_path_not_shaped_as_the_layout_is_not_read`: each `None`: `mangas/T/x.cbz` (no source), `mangas/Shounen/One Piece/One Piece - v01.cbz` (no tag), `mangas/S (EN)/x.cbz` (a file under a source), `mangas/S (EN)/T` (a title directory), `mangas/S (EN)/T/Chapter 1/p1` (below a chapter), `Mangas/S (EN)/T/x.cbz`, `mangas/S ()/T/x.cbz`, `mangas/S (E N)/T/x.cbz`. Defects: the tag check dropped (the `Shounen` case reads); "fourth from the end" relaxed to "any name above" (the `p1` case reads).
  - `the_thumbnails_dir_is_the_one_holding_the_first_thumbnails_name`: `thumbnails` → `""`; `Tachidesk/thumbnails` and `Tachidesk/thumbnails/a/b` → `Tachidesk`; `a/thumbnails/b/thumbnails/c` → `a`; `Tachidesk/mangas/S (EN)/T/x.cbz` and `thumbnailsX` → `None`. Defect: the last `thumbnails` name read (the `a/…/c` case reads `a/thumbnails/b`).
  - Shape (`shape/tests.rs`, its `dir`/`file` helpers): `a_root_holding_mangas_knows_it`: `mangas` (dir 0), `mangas/Comix (EN)` (dir 0), `mangas/Comix (EN)/RuriDragon` (dir 0), two CBZs, `thumbnails` (dir 9) → `holds_mangas("")` true, `holds_mangas("thumbnails")` false; under `Chapters/Tachidesk/` → true for `Chapters/Tachidesk`, false for `Chapters` and `""`. `a_chapter_alone_tells_the_shape_its_mangas`: only `mangas/Comix (EN)/RuriDragon/c.cbz`, no directory rows → true for `""`. Defect: only a directory row named `mangas` recorded. A root with no `mangas` → false.
- [ ] **Step 2:** `cargo test -p taiyaku-library rules:: -- --test-threads=8`: fails to build.
- [ ] **Step 3:** Implement. Run: pass. Apply each named defect by hand, watch its test fail, quote each. Clippy (Global Constraints).
- [ ] **Step 4: Commit:** "Read Tachidesk's download layout from a path and a root's shape".

### Task 2: The rule kind, in the engine and the rule editor's kind list

~110 calls.

**Files:** `rules.rs`: the module doc's "Five kinds" (six, with the kind's paragraph), `RuleKind` and its `FromStr`/`Display` (and the "five" in their docs, `:148`, `:168`), `Resolved` (private fields: the layout's mark, `unread_by: Option<i64>`, and a pending `(rule id, language)` if the fill is made in `Engine::resolve`), `resolve_without`'s `match` (`:553-593`), `series_from_capture` (`:605`), `reads_the_directory` (`:648`), the language fill (Interfaces), `reads_chapter`, `fields_settable_by` (`:968`); `rules/tests.rs`; `preview.rs` (`rows_for`'s `decided_here`) and `preview/tests.rs`; `web/src/rules.ts` (`RULE_KINDS` and its doc's "five" at `:24`, `ruleMechanism`), `web/src/AcceptForm.tsx`'s comment, `web/tests/rules.test.ts` (`:63`'s test name, `:66`, `:421`), `web/tests/RuleForm.test.tsx` (`:146-158`).

**Interfaces:** Consumes Task 1. Produces `RuleKind::BuiltinTachidesk` ↔ `"builtin-tachidesk"`; `Resolved::is_chapter(&self) -> bool` (Call 5); `Resolved::unread_by(&self) -> Option<i64>` (the rule that left the entry unread). The arm: on `tachidesk::chapter(rel_path)`, set the series (`Field::Series`, the rule's id), mark the chapter and give the tag's language by the fill; else on `thumbnails_dir(rel_path)` with `shape.holds_mangas(dir)`, set `unread_by`; else no match. `fields_settable_by` gives `{Series, Language}`. `ruleMechanism` gives `builtin on path → series, chapter, language` for the kind on `path`. **The fill** (Call 3, owner): the tag gives the language only where no other rule, before or after this one in order, sets one, and it wins over the root's default. A guarded set in the arm or a pending fill in `Engine::resolve` before `apply_root_fallback` is the implementer's choice: whichever passes both rule cases of the language test under the engine's own last-writer layering.

- [ ] **Step 1: Tests** (`rules/tests.rs`), over `the_directory_rule_then_defaults("parent")` plus `rule(5, "builtin-tachidesk", "", "path")` and a `Shape::of` of the paths named:
  - `the_layout_names_its_title_as_a_captured_series_and_marks_a_chapter`: the RuriDragon file → series RuriDragon, provenance 5, `series_was_captured`, `is_chapter`, chapter 10 (by rule 3); Dandadan's `(1r0n).cbz` → `is_chapter`, chapter `None`. Defect: the mark not set.
  - `the_title_wins_over_seeded_rule_four`: `mangas/MangaDex (EN)/The Apothecary Diaries_ Maomao's Notes from the Inner Palace/Bufo Bufo Scans_Vol.15 Ch.61 - Fox vs Raccoon Dog_ A Game of Wits.cbz` beside a second file of that title → the title, provenance 5; the same engine without row 5 → `Bufo Bufo Scans_Vol.15 Ch.61 - Fox` (the control). Defect: the arm sets no series.
  - `the_tag_gives_the_language_unless_a_rule_did_and_beats_the_root_default`: no default and no rule → `en`, provenance 5; root `default_language` `ja` → `en`, provenance 5, not `is_root_fallback`; the `ALL` source with root `ja` → `ja`, `is_root_fallback`; the `ALL` source with no default → none; a prefix rule on `mangas/` setting `fr` ordered before row 5, under an id that is neither 0 (the root's sentinel) nor another row's → `fr`, that rule; the same rule at ordinal 6, after row 5 → `fr`, that rule. Defects: the fill after the root's fallback (reads `ja` over `en`); the tag set over the earlier rule (reads `en` over `fr`); the fill over the later rule (reads `en` over `fr`); `ALL` filled as a language (reads `all`).
  - `thumbnails_beside_mangas_are_left_unread_and_nothing_else_is`: with `mangas/…` in the shape, `unread_by("thumbnails")` is 5; without it, `None`; a layout chapter's is `None`. Defect: the shape check dropped.
  - `a_disabled_layout_rule_reads_as_without_it`: with `www.mangakakalot.gg_Chapter 1.cbz` beside it in the shape (alone, Dandadan's directory holds one unnumbered book and is no series directory), `enabled: false` → Dandadan's `(1r0n).cbz` is no chapter, its series Dandadan by rule 1, no language; `thumbnails` not unread. Defect: the fill or the unread mark made outside the rule loop's `enabled` check (reads `en`; `thumbnails` unread).
  - `the_layout_is_read_whatever_its_match_on`: row 5 on `name` gives what it gives on `path`. Defect: the arm reading `match_target`.
  - `a_later_capture_the_title_qualifies_is_restored` (O89), with row 5 on `name`: a regex rule 6 capturing `Spy` from `mangas/S (EN)/Spy X Family/Spy - c1.cbz` → `Spy X Family`, provenance 5. Defect: the kind left out of `reads_the_directory` (provenance 1, the directory rule's).
  - `reads_chapter_counts_a_layout_chapter` (Dandadan's file, true). Defect: `reads_chapter` reading `chapter.is_some()`.
  - The kind's `FromStr`/`Display` round trip and `fields_settable_by`, beside the existing ones.
  - `preview/tests.rs`: `the_preview_lists_an_entry_the_layout_leaves_unread_as_matched` (`preview_with_rows` selecting row 5 over a scanned root holding `mangas/…` and `thumbnails/`: a row for `thumbnails` whose `matched` is true; the row's presence proves nothing, since with the defect it is still listed as a near-miss). Defect: `decided_here` reading provenance alone (`matched` false).
  - Web: `RULE_KINDS` ends with `builtin-tachidesk` (`rules.test.ts`, `RuleForm.test.tsx`'s six options); `ruleMechanism` as in Interfaces.
- [ ] **Step 2:** Run `cargo test -p taiyaku-library rules:: preview:: -- --test-threads=8` into a log: the new tests fail.
- [ ] **Step 3:** Implement. Remove Task 1's `expect(dead_code)` lines. Run: pass; watch each named defect fail, quoted. Then the whole `taiyaku-library` suite (no expectation may change: no store holds the kind yet). Web from `web/`: `./node_modules/.bin/vitest run --project jsdom --reporter=default tests/rules.test.ts tests/RuleForm.test.tsx`, `tsc`, biome as `scripts/check-all.sh` runs it. Clippy.
- [ ] **Step 4: Commit:** "A rule kind for Tachidesk's layout".

### Before Task 3: rebase onto main

- [ ] `git -C <worktree> fetch`, then `git rebase origin/main` (never a merge of main). O831 PR 1, print-fix PR 2 and the lint lane's pedantic part 1 may have merged. **Part 1 edits `derive.rs` and `rules.rs` mechanically** (no renames), so Tasks 1 and 2's `rules.rs` hunks may conflict: keep both sides' intent and re-run Task 2's tests. Check: `git range-diff <old-base>..<old-head> <new-base>..HEAD` shows only conflict resolutions, and `cargo test -p taiyaku-library rules:: -- --test-threads=8` passes. Record the new BASE in the ledger.
- [ ] The migration slot does not hold Task 3: it takes the next free number on the base (Storage). The rebase before the gate (Task 8 Step 0) renumbers it to the coordinator's slot if that differs: rename the file, the `MIGRATIONS` line, `SCHEMA_VERSION`, and the schema tests' names and `MIGRATIONS[..N]` slices, nothing else, in one commit.

### Task 3: The rule, seeded after every rule

~100 calls. If more than 30 existing tests change expectation, stop after Step 4's list and report (the controller may split the rest).

**Files:** Create `schema/043_tachidesk_rule.sql` (Storage, above: the next free number); Modify `schema.rs` (the `MIGRATIONS` line after the last, `SCHEMA_VERSION`), `schema/tests.rs`, `rules/tests.rs` (`a_fresh_librarys_export_names_the_four_seeded_defaults` names the kinds and `an_export_is_ordered_by_ordinal_so_a_reimport_layers_the_same_way` pins ordinals 1 to 4; both now see five rules), and each test Step 4 lists.

- [ ] **Step 1: Tests** (`schema/tests.rs`, a helper shaped like `rules_after_38` migrating to 42, applying an edit, then to 43, and reading the rows as it does):
  - `migration_43_seeds_the_tachidesk_rule_after_every_rule`: an as-seeded store → the directory rule, seeded 2, 3, 4 (`directory_rule`, `seeded_two_to_four`), then `builtin-tachidesk` at ordinal 5, enabled, every root, `''`, `path`, the note, `kept_seed` 0. Control (no defect): it pins the row the next two vary.
  - `migration_43_seeds_it_after_a_rule_dragged_last`: rule 2 at ordinal 900 and a person's rule at 500 → the new row at 901. Defect: a literal ordinal 5.
  - `migration_43_seeds_it_into_a_store_with_no_rules`: every rule deleted → ordinal 1. Defect: `max(ordinal) + 1` without the `coalesce` (no row, or NULL, fails the NOT NULL).
  - `a_fresh_store_reads_the_layout`: `Library::open_in_memory`, `rules::read`'s last row is the kind; `Engine::load` resolves Dandadan's `(1r0n).cbz` as a chapter. Defect: the `MIGRATIONS` line and `SCHEMA_VERSION` left as they were (the last row is rule 4).
- [ ] **Step 2:** Run `cargo test -p taiyaku-library schema:: -- --test-threads=8`: fails.
- [ ] **Step 3:** Implement. Run: pass; watch the three named defects fail.
- [ ] **Step 4:** Run the three crates' tests into a log. List each test whose expectation changes, with its old and new value and the reason, which must be "a store's seeded rules now end with the Tachidesk rule"; any other reason is a defect, reported. Re-pin each to the new list, keeping what it is for. Clippy.
- [ ] **Step 5: Commit:** "Seed Tachidesk's layout as a rule after every rule".

### Task 4: Derive reads the layout

~140 calls.

**Files:** `derive.rs`: `DeriveReport::tachidesk_thumbnails` (a doc saying what it counts), `admit` (`:2371`; refuse and count an entry with `unread_by()` set, after the readable check, before `Seen` is built), every `resolved.chapter` that asks whether an entry is a chapter (`Seen::produces`, `is_loose`, `classify`'s `unless_held`, the early pass's `waiting_chapters`; `rg -n 'resolved\.chapter' crates/taiyaku-library/src/derive.rs` and sort each hit into "is it a chapter" or "its number"), `is_loose`'s arm for a chapter no rule numbers (Call 6), and the docs these make false (`admit`, `is_loose`, `Loose`, `loose_chapters`); Create `derive/tachidesk_tests.rs`; make `chapter_tests`' `derived`, `archives`, `entry_of`, `works`, `matching_off` `pub(super)`. In `crates/taiyaku-serve/src/config_api.rs`, `derive_report_json` destructures `DeriveReport` with no `..` (`:1538`): add the field there and its `"tachidesk_thumbnails"` key, so the server builds after this task.

**Interfaces:** Consumes Tasks 1 to 3. Produces `DeriveReport::tachidesk_thumbnails: usize` and its key in `derive_report_json`'s JSON, for Task 5.

- [ ] **Step 1: Tests** in `derive/tachidesk_tests.rs`, on trees written with `scan::tests::{write_archive, write_pages}` under the seeded rules, the layout at the root's top unless named:
  - `every_file_of_a_title_is_a_member_of_its_titles_entry`: `mangas/Mangakakalot (EN)/Dandadan/` with `www.mangakakalot.gg_Chapter 0.1.cbz`, `…_Chapter 1.cbz`, `…_(1r0n) f.cbz`, `…_(1r0n).cbz` → one work, Dandadan's entry, members in that order, `chapter_declared` NULL on the last two, title "Chapters 0.1–1", edition language `en`. Defect: `is_loose` and `classify`'s `unless_held` both reading `resolved.chapter` (three works). With `is_loose` alone reading it, `join_by_name` still files both in the entry (`derive.rs:2717-2733`), so that defect is the match-pass test's.
  - `thumbnails_beside_mangas_are_neither_a_book_nor_hashed`: that tree plus `thumbnails/` of two pages → no work for it, `tachidesk_thumbnails` 1, its `scan_entry.sha256` NULL, `FOLDER_SIZINGS` without it, `unreadable.total()` 0. Defect: counted but admitted (a `thumbnails` work appears).
  - `thumbnails_with_no_mangas_beside_them_stay_a_book`: `Art/thumbnails/` alone → a work in no series; count 0. Defect: the `holds_mangas` check dropped (no book, count 1).
  - `a_paused_directorys_thumbnails_are_left_unread_from_its_chapters_paths` (Review Focus 4): a tree whose `mangas` holds a chapter saved as page images (so its row has pages and is no held member) and `thumbnails/`; derive with the Tachidesk rule disabled (`thumbnails` becomes a book), `pause` the root, enable the rule and derive: the count is 1 and no group writes the old book (the report's `works` is 1, the entry alone). The old book stays with its member, since derive retires no work whose file is still scanned and placed nowhere (`derive.rs:4320-4322`); Task 7 records it. Assert first that `frozen_entries` passes no `mangas` row (the fixture's point). Defect: Task 1's ancestor recording dropped (the book is written again: count 0, `works` 2).
  - `a_layout_chapter_saved_as_a_directory_of_images_is_one_member` (Review Focus 3): `mangas/S (EN)/T/Ch.1.cbz`, `mangas/S (EN)/T/Oneshot/` holding `p1/` and `p2/` page directories, and `mangas/S (EN)/T/Ch.2/` of pages → T's entry holds `Ch.1.cbz`, `Ch.2`, `Oneshot` (the last with both directories' pages), no other work. Defect: `Seen::produces` reading `resolved.chapter` (`Oneshot` defers; `p1`, `p2` become works of a series `Oneshot`).
  - `a_numberless_layout_chapter_naming_a_volume_goes_to_the_entry_with_matching_off` (Review Focus 5): matching off (`matching_off`); `mangas/S (EN)/T/Vol.1.cbz`, `Vol.2.cbz`, `Ch.3.cbz` → one work, T's entry, `Ch.3` then the two numberless; no work with a volume. Check first that `volume_number_marked` reads `Vol.1` and `chapter_number` reads nothing from it; pick other names if not. Defect: Call 6's arm dropped (two volume works).
  - `two_sources_of_one_title_share_its_entry` (Review Focus 1): `mangas/Comick (Unoriginal) (ALL)/T/Ch.1.cbz` and `mangas/Comix (EN)/T/Ch.2.cbz` → one entry, one edition, language `en` (the first file in page order fills none, so the second decides). Defect: `ALL` filled (language `all`).
  - `a_mangas_tree_without_source_tags_keeps_its_volumes` (Review Focus 2): `mangas/Shounen/One Piece/One Piece - v01.cbz`, `v02` → two volume works of One Piece, no entry. Defect: the tag check dropped (`Shounen` read as a source: One Piece becomes an entry of two numberless chapters).
  - `the_layout_deep_under_a_root_reads_the_same`: the Dandadan files under `Chapters/Tachidesk/` beside `Chapters/Tachidesk/thumbnails/` and a `Volumes/S/S - v01.cbz`, `v02` tree → the same entry, the count 1, S's volumes untouched. Defect: the layout read only where `mangas` is the path's first name (nothing under `Chapters/Tachidesk/` read).
  - `the_match_pass_lists_a_numberless_layout_chapter`: `loose_chapters` names Dandadan's `(1r0n).cbz`, shaped like `the_match_pass_lists_the_same_chapters_derive_puts_in_entries`. Defect: `is_loose` alone reading `resolved.chapter` (`loose_chapters` calls it directly, `derive.rs:6112`, and nothing files the chapter afterwards).
  - `a_second_derive_over_the_layout_writes_nothing`, as the existing idempotence tests read it, and the count is 1 again. Control (no defect).
- [ ] **Step 2:** Run `cargo test -p taiyaku-library tachidesk_tests -- --test-threads=8` into a log: they fail.
- [ ] **Step 3:** Implement. Run: pass; watch each named defect fail, quoted. Then the three crates' tests: an existing test whose expectation changes is a finding, reported with its reason. Clippy.
- [ ] **Step 4: Commit:** "Derive reads Tachidesk's layout: its files are chapters of their title, its thumbnails unread".

### Task 5: The scan report and the CLI count the thumbnails left unread

~90 calls.

**Files:** as the Files table's row 5. the wire key is Task 4's (`derive_report_json`) and this task tests it; `derive_summary` adds the clause after 5c-1's two and its doc's list of print-when-non-zero fields; `Derived` gains the field and its comment's count goes from forty-seven to forty-eight; `DeriveSection` draws a `Count` after `chapters_by_name`; each typed `Derived` in the tests gains it at 0.

- [ ] **Step 1: Tests:** the wire test beside 5c-1's (`config_api/tests.rs`, the one asserting `chapters_by_name`) names `tachidesk_thumbnails` at 1; the CLI test beside its `chapters_by_name` one prints the clause at 1 and not at 0 (defect: printed at 0); `ScanReport.test.tsx`: `draws every field of both reports` counts 64 (its comment says so), and the `it.each` label table draws `tachidesk_thumbnails` with its label at 0 (`data-zero`) and at 1 (defect: `DeriveSection` drawing no row for it: 63, and no label row). Defect: the key left out of the JSON (the wire test fails).
- [ ] **Step 2:** Run each: the CLI and web tests fail; the wire test passes, since Task 4 wrote the key, so watch its defect by taking the key out by hand. Implement. Run: pass; watch the three defects fail. Web from `web/`: `./node_modules/.bin/vitest run --project jsdom --reporter=default tests/ScanReport.test.tsx tests/RootRow.test.tsx tests/RuleEditor.test.tsx tests/RemoveRoot.test.tsx`, `tsc`, biome, and the browser project over `tests/Config.browser.test.tsx` (CI never runs it). Clippy on `taiyaku-serve` and `taiyaku-cli`.
- [ ] **Step 3: Commit:** "The scan report counts Tachidesk's thumbnails left unread".

### Task 6: Real material: the prediction, then the run

"Checks that prove it", on 5a's Tachidesk copy. Never write, chmod or move anything under `/home/davey/temp/manga-test`, never open its `library.db`, never hard-link from it. ~110 calls.

- [ ] **Step 1: The copy.** Stamp a marker file in BIG. `cp -a` `/home/davey/temp/manga-test/Tachidesk` to `BIG/real/Tachidesk` (3.7 GiB). `sha256sum` its files into `EV/real/digests.txt`.
- [ ] **Step 2: The prediction**, before any build of HEAD reads the copy, from the simulation table above, the digests and the code's rules: per title, the series name, the entry's member count (its files less byte-identical copies, which stay one member), the first and last members in place order, the title words, and Dandadan's two numberless files last; no other work; no `thumbnails` work and the count 1; one edition per entry under the root's key with kind `fan` and language `en`; `chapters_in_entries` the members' sum and `chapters_by_name` 0, with matching on and off alike. For BASE (the before): Dandadan's two numberless files are works of their own in Dandadan, `thumbnails` is a work in no series, and no edition has a language. Write `EV/real/prediction.md` with a UTC stamp; seal it by putting its `sha256sum` in the ledger.
- [ ] **Step 3: The run.** Release build of HEAD (`CARGO_TARGET_DIR=BIG/target-release`). A store in BIG with one library `Manga`, matching on, holding `BIG/real/Tachidesk` with key `en-web`, kind `fan` and no default language; `library scan`; serve it on `127.0.0.1:4399` as a background task (PID in the ledger; `local`/`pw`) and read every series page and the scan report over HTTP (`/api/library/series/{id}`, `/api/library/scans`) into EV. Matching off through the API, scan again, read again. Then BASE in a detached worktree (`git worktree add --detach BIG/base <BASE>`), its release build over a second store, matching on, read the same.
- [ ] **Step 4: Compare** per title to the prediction; explain every difference in `EV/real/report.md` before going on; a difference that is a defect stops the task for the controller. While the server runs, the controller may show the owner the rule list's new rule and the report's line; words the owner gives go in the ledger, and a fix commit sets them before Task 7.
- [ ] **Step 5: The live store:** `cp` the NAS `library.db` and its `-wal` (as 5c-1's Task 10 did; never opened in place) into BIG. Count `scan_entry` rows whose path has a `mangas` name four from its end or a `thumbnails` name (a `LIKE` prefilter, then Call 2's test by hand on each hit): 0 means nothing live changes on deploy. Note the live rules' largest ordinal, where the seed lands. If HEAD's no-walk `library derive` runs on a copy without reaching the NAS paths, run it and record that it writes, rekeys and folds no work. Delete the copies.
- [ ] **Step 6: Isolation:** `find /home/davey/temp/manga-test -newer <marker>` prints nothing. Stop the server by its PID, remove the BASE worktree, then delete `BIG/real` (its own Bash call, absolute path).

### Task 7: The docs

- [ ] **Step 1: `docs/notes.md`**, "Content matching PR 5c-2: Tachidesk's layout (<date>)" after 5c-1's section: what the rule reads and does; the calls (the tag is the last group, `ALL` fills none, a source with no tag is not the layout, the `thumbnails` entry is the directory itself, a layout chapter no rule numbers always goes to the entry, the tag wins over the root's default, owner 2026-12-11); what BASE made of the same names; the real-material run against its sealed prediction; the live store's state at deploy; the sweep and the reviews; that the owner sets the directory's key, kind and language at deployment. Figures only where a later reader needs them; the migration by name, not number.
- [ ] **Step 2: `docs/status.md`** by its open-items ritual: **O800 closed** as the five-part edit (the row's checkbox and annotation, its prose bullet, the test count's two sites, the "closed — leaving N" sentence and the "What remains" line); rows from O854 for what the build, the sweep and the reviews found, opened the same way; a paragraph for this PR beside 5c-1's. Grep `O800` and each touched O-number across `docs/` and `web/src/` and read every hit. O836 stays open unless Davey folds it in. The book a rule now leaves unread stays with its member (Task 4's paused test): add it to O243 ("what re-filing leaves behind") if that row's words cover it, else open it as O854.
- [ ] **Step 3: Commit:** "The notes and the status record content matching PR 5c-2".

### Task 8: The gate

- [ ] **Step 0:** `git -C <worktree> fetch`, then `git rebase origin/main` with "Before Task 3"'s checks (range-diff, the `rules::` tests, the new BASE in the ledger), and the migration slot's renumber if the coordinator's slot differs ("Before Task 3", second bullet). Commit the renumber alone.
- [ ] **Step 1:** Copy the template wrapper `/home/davey/.local/state/agents/taiyaku/content-chapters-5c/corpus-fix-gate-b-53c11cd9/run.sh` to `EV/gate-<head8>/run.sh`, pinning `head` to HEAD and `base` to BASE; it exports `TAIYAKU_CORPUS=/home/davey/projects/taiyaku/corpus` and the thread counts, checks the worktree is clean and pinned before and after, and records into `gate.status`. Start it as a systemd user unit, as that run's `service.txt` shows: `systemd-run --user --unit=taiyaku-5c2-gate-<head8>.service --working-directory=<worktree> /usr/bin/env -u CARGO_TARGET_DIR -u CARGO_LLVM_COV_TARGET_DIR -u CARGO_HOME -u CARGO_NET_OFFLINE -u NODE_OPTIONS -u NODE_V8_COVERAGE -u DEBUG -u TMPDIR /usr/bin/bash EV/gate-<head8>/run.sh EV/gate-<head8>`.
- [ ] **Step 2:** The verdict is `gate.status`: `gate_command_exit=0`, `exit=0`, both scopes "clean and pinned". Quote the log's `all green` line and its corpus release run: the line `==> cargo test --workspace --all-features --release corpus:: -- --nocapture --test-threads=1` and the `test result:` lines after it. Fix the Rust test count in `docs/status.md` if the count check says so (both sites), commit, and gate again. A browser test the gate reports NOT MEASURED runs locally.

### Task 9: The mutation sweep

- [ ] **Step 1:** A detached worktree of HEAD (`git worktree add --detach BIG/mutants HEAD`, its own `CARGO_TARGET_DIR`), and in it: `flock /run/user/1000/taiyaku-mutants.lock sh -c 'while pgrep -x cargo-mutants >/dev/null; do sleep 30; done; exec scripts/mutants.sh --since BASE' >| EV/mutants.log 2>&1`. Read the verdict and the unviable count; no verdict reads at face value.
- [ ] **Step 2: Triage** each survivor on the branch: kill it with a test, watched failing with the mutant applied by hand, or add it to `docs/mutants-baseline.md` with its reason. Commit fixes before sweeping again (the sweep diffs commits); gate again (Task 8) after the last fix. Remove the detached worktree.

## Finishing (controller)

- A fresh whole-branch review (opus) of `git diff BASE..HEAD`, every commit; tell Davey what it found before opening the PR. Fix rounds; review the fixes; grep each fixed finding's shape across the branch.
- The pre-merge claim check over the notes section, the status rows and the PR body (short; it becomes the squash message), again after every correction, scoped to that correction.
- Main's CI deploys every merge to the NAS: Task 6 Step 5 is the evidence that nothing live moves.
