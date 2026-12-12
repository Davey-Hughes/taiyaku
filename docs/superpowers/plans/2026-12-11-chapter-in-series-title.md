# A Chapter Phrase in a Series Title (O836) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A name that begins with its series' title reads its chapter from the text after the title, in the rules engine and where a loose chapter is placed, so the three "No Game No Life Chapter 2 - Eastern Union Arc - vNN" files derive as volumes 1 to 3 with matching on and off.

**Architecture:** `taiyaku-read` gains a helper that says where a title ends in a name (ignoring case) and two readers that run the existing chapter scans from a char index with the text before it still in view. `rules::Engine` re-reads a `builtin-chapter` rule's chapter once every rule has run, against the series the rules gave; `chapter_entry` gains a place reader that skips the same title, and `derive::classify` calls it with the entry's series. `chapter_number`, `read_chapter_name`'s behaviour, `derive::is_loose` and `Resolved`'s fields stay as they are.

**Tech Stack:** Rust (`taiyaku-read`, `taiyaku-library`), cargo test, `scripts/check-all.sh`.

**Spec:** `docs/superpowers/specs/2026-12-11-chapter-in-series-title-design.md`. Recon facts: `/home/davey/.local/state/agents/taiyaku/o836-chapter-in-title/recon/report.md`.

## Global Constraints

- Worktree `W=/home/davey/projects/taiyaku/.claude/worktrees/o836-chapter-in-title`, branch `o836-chapter-in-title`. Logs and evidence go to `EV=/home/davey/.local/state/agents/taiyaku/o836-chapter-in-title/evidence`, never under `target/`.
- The Bash tool runs zsh with noclobber: start a log with `>|`. `cd` is zoxide: use absolute paths, `git -C`, and `builtin cd $W &&` only where a command needs the worktree as its directory.
- Read ranges, not files: `rg -n`, then `sed -n`. Run test commands into a log and read the summary lines; record each exit code in `<log>.exit`.
- Focused tests: `cargo test -p <crate> --lib -- <filters> --test-threads=8`. Crates: `taiyaku-read`, `taiyaku-library`, `taiyaku-cli`.
- **Task close-out, every task, before its commit:** the whole of each crate the task touched (`cargo test -p <crate> --lib -- --test-threads=8`), `cargo fmt --all --check`, `cargo clippy -p taiyaku-read -p taiyaku-library --all-targets --all-features -- -D warnings`, the same with `-W clippy::pedantic` showing no warning on a line the task added (check against `git -C $W diff -U0`; `too_many_lines` excepted), and `node scripts/check-comments.mjs`.
- New `pub fn`s carry `#[must_use]` and a doc comment.
- Comments say why only: the reason, the invariant, what breaks if it changes. No history, no measurements, no PR story; a comment may name O836 or the design doc. If the comment guard puts a crate over its budget, shorten comments; do not raise `scripts/comment-budget.json`.
- No migration, no dependency change, no `Cargo.lock` change.
- `taiyaku_read::chapter_number` does not change, and `read_chapter_name` reads every whole name as it does now: `names_tsv_is_the_committed_list`, `the_product_reads_every_name_as_the_frozen_reader` and `the_product_number_check_is_the_frozen_one` (all in `taiyaku-cli`) stay green and untouched.
- The 5c-2 branch (`content-chapters-5c2`) rewrites `derive::is_loose`, adds `Resolved::is_chapter` and a Tachidesk arm after `BuiltinSeries` in `rules.rs`. Do not edit `is_loose`, `Resolved`'s fields or methods, or the rule-kind arms of `resolve_without`.
- Every behaviour test is watched failing twice: red before its code exists, and red with its named defect hand-applied to the finished code, then reverted and rebuilt. Each watch's log is `$EV/watched-<test>-<defect>.log`.
- One implementer at a time. One commit per task on the branch (Task 4 makes two); no AI credit in messages; do not push.
- The NAS listings, the Tachidesk names and the listings made from the corpus and manga-test stay outside the repository and are never committed. `/home/davey/temp/manga-test` is read by name only (`find`); never write, chmod or delete under it.
- Notes cite no branch SHAs: describe a commit or give its UTC time.
- **The gate**, from `$W`: `TAIYAKU_CORPUS=/home/davey/projects/taiyaku/corpus NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| $EV/gate.log 2>&1; echo "exit $?" >| $EV/gate.exit`. Never pipe it through `tail`; quote its `all green` line and the exit file.

## Review Focus

1. **Titled volumes in a directory that qualifies the title** (`… Eastern Union Arc (Digital)/… Eastern Union Arc - v01 (2024).cbz`): O89's reconcile restores the directory's series, which the name does not begin with. A person expects volumes. Task 2's `a_qualifying_directory_does_not_hide_the_title_the_name_begins_with` pins it; it holds because the check runs before the reconcile.
2. **A name in another case than its directory** (`no game no life chapter 2 - …` under the title-case directory): the same skip. Task 2's `the_series_title_is_matched_ignoring_case`; Task 3's place test with a lower-cased series.
3. **A title with non-ASCII letters**: the index is a char count, so a reader starts after the title, not inside it. Task 1's `a_title_ends_at_a_char_count_ignoring_case` and `a_chapter_name_read_from_a_char_index_counts_chars_not_bytes`.
4. **A name that runs on from its title with no break** (`Foo/Fooc5 - Chapter 2.cbz`): no chapter appears that the whole name did not read. Task 1's boundary asserts and Task 2's `a_marker_inside_a_word_after_the_title_stays_no_marker`.
5. **An admin's own chapter rule** (a regex `chapter` capture of the title's number): kept as written. Task 2's `a_regex_chapter_capture_inside_the_title_is_kept`.
6. **A library derived before the fix, derived again after it**: derive writes a name's chapter into `member.chapter_declared` with `chapter_source = 'filename'` (`write_chapters`, derive.rs:5332-5385; read back at :3398-3430). A person expects the re-derive to place `… - c005` as 5 and the volumes as volumes, not to keep a stale filename-sourced 2. Task 3 Step 1b pins it.

## Decided here

The design's "Left to the builder", and the callers it does not name.

- **Where the check lives.** In `Engine::resolve_without` (rules.rs:522), after the rules loop (rules.rs:537-619) and before O89's reconcile (rules.rs:620). After every rule, because seeded rule 4, which gives a flat root's series, runs after `builtin-chapter` (ordinals 3 and 4, `schema/003_scanner.sql:132-133`). Before the reconcile, which is not a rule, so the title is the one the name was read with (Review Focus 1). `resolve`'s lone-book rerun and `reads_chapter` (rules.rs:514) go through `resolve_without`, so both get it.
- **A builtin reading told from a capture.** `resolved.provenance[&Field::Chapter]` names a rule id; the check acts only when the compiled rule with that id has kind `RuleKind::BuiltinChapter`.
- **"The chapter rule no longer gave a chapter".** The check sets `resolved.chapter` to `None` and removes `Field::Chapter` from `provenance`, then sets the re-read through `set_number` when there is one. So `preview`'s matched-files count (preview.rs:403-404) and override chains (preview.rs:1038-1056) never credit the chapter rule with a chapter the file does not have. `Resolved` gains nothing.
- **Ignoring case.** No fold helper exists (`rules::qualifies` compares exactly). A new `taiyaku_read::title_end` compares char by char under `char::to_lowercase`, and both crates call it.
- **Reading after the title, boundary kept.** `chapter_number_from` is `marked_at` started at a char index: its `before` text is the whole prefix, so `Fooc5` stays no chapter. `read_chapter_name_from` starts its marker search at the matching byte of its text, with `starts_token` still seeing the byte before. The two differ only for a title that ends inside a marker (`Foo c`); the real-name check reports any such name.
- **How placing learns the title.** `chapter_entry::place_of` keeps its signature and delegates to a new `place_in(file_name, series, declared)`. Only `derive::classify`'s call (derive.rs:2594) moves to `place_in`, passing the `series` it destructures from `Seen`: `admit` takes it out of `resolved` (derive.rs:2385), so `resolved.series` is `None` in `classify`. `is_loose` (derive.rs:2462) and the corpus check (corpus.rs:297) keep `place_of`.
- **Limits, recorded in the notes and not fixed here** (ask the controller whether any needs a row): `is_loose` reads an extra or range mark from the whole name (5c-2 rewrites it); `chapter_matches::chapters` (chapter_matches.rs:116) reads a loose chapter's name whole for the match pass; placing uses the series after O89's restore, so a loose chapter in a qualifying directory is placed by its whole name; `reads_chapter` resolves with no shape, so a title only the directory gives is not skipped there (copies.rs:395-411 asks it only where `copy_chapter` is null and nothing is declared).

## Files

- Modify `crates/taiyaku-read/src/naming.rs` (two fns after `chapter_number`, :475-477), `crates/taiyaku-read/src/chapter_name.rs` (:49-75), `crates/taiyaku-read/src/lib.rs` (re-exports :27 and :30-33).
- Modify `crates/taiyaku-library/src/rules.rs` (module doc :30-45, `resolve`'s doc :484-485, `reads_chapter`'s doc :511-513, a call at :619-620, one private `Engine` method).
- Modify `crates/taiyaku-library/src/chapter_entry.rs` (:28-52) and `crates/taiyaku-library/src/derive.rs` (:2591-2597).
- Tests in `crates/taiyaku-read/src/naming/tests.rs`, `crates/taiyaku-read/src/chapter_name/tests.rs`, `crates/taiyaku-library/src/rules/tests.rs`, `crates/taiyaku-library/src/chapter_entry/tests.rs`, `crates/taiyaku-library/src/derive/chapter_tests.rs`.
- Docs: `docs/notes.md` (a section at the end), `docs/status.md`, `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` §1 (:339-345), this design's Status line.
- Uncommitted: a scratch test appended to `crates/taiyaku-library/src/derive/tests.rs` for Task 4, reverted after.

Tests below share one constant per test module: `const NGNL: &str = "No Game No Life Chapter 2 - Eastern Union Arc";` (45 chars).

---

### Task 1: Readers that start after a title

**Files:**
- Modify: `crates/taiyaku-read/src/naming.rs:475-477`, `crates/taiyaku-read/src/chapter_name.rs:49-75`, `crates/taiyaku-read/src/lib.rs:27,30-33`
- Test: `crates/taiyaku-read/src/naming/tests.rs` (after `a_marker_must_start_a_word_rather_than_end_one`, :151), `crates/taiyaku-read/src/chapter_name/tests.rs` (after `a_marker_and_its_extra_each_stand_alone_as_a_token`, :161)

**Interfaces:**
- Produces, re-exported from `taiyaku_read`:
  - `pub fn title_end(name: &str, title: &str) -> Option<usize>` (naming.rs): when `name` begins with `title`, each char pair equal under `char::to_lowercase` (compared as iterators), the number of chars of `name` the title covers; else `None`.
  - `pub fn chapter_number_from(name: &str, from: usize) -> Option<f64>` (naming.rs): `chapter_number`'s scan (`marked_at` over `CHAPTER_MARKERS`) from char index `from`, the chars before it still in view. `chapter_number_from(n, 0) == chapter_number(n)`.
  - `pub fn read_chapter_name_from(file_name: &str, from: usize) -> ChapterName` (chapter_name.rs): `read_chapter_name` with the chapter marker sought only where it starts at or after the `from`th char. `from` counts chars of `file_name`; `stem` cuts only at the end and `without_parens` maps char for char, so it is the same char of the text read; turn it into a byte offset of that text with `char_indices`, an offset past the end reading no chapter. The volume hint is still read from the whole name. `read_chapter_name` becomes `read_chapter_name_from(file_name, 0)`.

- [ ] **Step 1: Write the failing tests**

naming/tests.rs:

```rust
#[test]
fn a_title_ends_at_a_char_count_ignoring_case() {
    assert_eq!(title_end(&format!("{NGNL} - v01 (2024).cbz"), NGNL), Some(45));
    let lower = format!("{} - v01 (2024).cbz", NGNL.to_lowercase());
    assert_eq!(title_end(&lower, NGNL), Some(45));
    assert_eq!(title_end("Ōkami c5.cbz", "ōKAMI"), Some(5));
    assert_eq!(title_end("No Game No Life - v01 (2014).cbz", NGNL), None);
    assert_eq!(title_end("Foo", "Foobar"), None);
}

#[test]
fn a_chapter_read_from_an_index_keeps_what_precedes_it_in_view() {
    assert_eq!(chapter_number_from(&format!("{NGNL} - c005.cbz"), 45), Some(5.0));
    assert_eq!(chapter_number_from(&format!("{NGNL} - v01 (2024).cbz"), 45), None);
    assert_eq!(chapter_number("Fooc5.cbz"), None);
    assert_eq!(chapter_number_from("Fooc5.cbz", 3), None);
    assert_eq!(chapter_number_from("Foo c5.cbz", 3), Some(5.0));
    for name in ["Kaguya-sama wo Kataritai - v02 c029.cbz", "Vol. 3 Ch. 21.cbz", "Chapter 15 - Volume 2.cbz", "単行本第7話.cbz"] {
        assert_eq!(chapter_number_from(name, 0), chapter_number(name), "{name}");
    }
}
```

chapter_name/tests.rs:

```rust
#[test]
fn a_chapter_name_read_from_an_index_skips_the_chapter_in_the_title() {
    let after = |tail: &str| read_chapter_name_from(&format!("{NGNL}{tail}"), 45);
    assert_eq!(after(" - c005.cbz").number, Some(5.0));
    let extra = after(" - c005_extra.cbz");
    assert_eq!((extra.number, extra.extra), (Some(5.0), true));
    assert_eq!(after(" - c001-005.cbz").range, Some((1.0, 5.0)));
    let volume = after(" - v01 (2024).cbz");
    assert_eq!((volume.number, volume.volume_hint), (None, Some(1)));
    assert_eq!(read_chapter_name_from("Fooc5.cbz", 3).number, None);
    for name in ["Chapter 8 - Volume 2", "Vol.18 Ch.170.5", "S - c182-228.cbz", "c065_extra"] {
        assert_eq!(read_chapter_name_from(name, 0), read_chapter_name(name), "{name}");
    }
}

#[test]
fn a_chapter_name_read_from_a_char_index_counts_chars_not_bytes() {
    assert_eq!(read_chapter_name_from("ÉÉÉÉ c2 - c5.cbz", 7).number, Some(5.0));
}
```

- [ ] **Step 2: Run them red** — `cargo test -p taiyaku-read --lib -- naming:: chapter_name:: --test-threads=8 >| $EV/task1-red.log 2>&1`. Expected: does not compile (the three fns are not defined).

- [ ] **Step 3: Implement the three fns and the re-exports** as the Interfaces block says; `read_chapter_name` delegates to `read_chapter_name_from`.

- [ ] **Step 4: Run them green** — the Step 2 command into `$EV/task1-green.log`; expected all pass.

- [ ] **Step 5: The frozen readers** — `cargo test -p taiyaku-cli -- the_product_reads_every_name_as_the_frozen_reader the_product_number_check_is_the_frozen_one names_tsv_is_the_committed_list --test-threads=8 >| $EV/task1-frozen.log 2>&1`; expected 3 passed.

- [ ] **Step 6: Watch each test fail on its defect**, hand-applied to the finished code, one at a time:
  - `a_title_ends_at_a_char_count_ignoring_case`: exact compare (`name.starts_with(title)`) fails the lower-cased line; the byte length (`title.len()`) fails `Ōkami` with 6.
  - `a_chapter_read_from_an_index_keeps_what_precedes_it_in_view`: scanning `chars[from..]` alone reads 5 from `Fooc5`.
  - `a_chapter_name_read_from_an_index_skips_the_chapter_in_the_title`: ignoring `from` (search from 0) reads 2 for `c005`.
  - `a_chapter_name_read_from_a_char_index_counts_chars_not_bytes`: `from` used as a byte offset reads 2.

- [ ] **Step 7: Task close-out** (Global Constraints), then commit `crates/taiyaku-read`: "Read a chapter from after a title in taiyaku-read (O836)".

---

### Task 2: The rules engine reads the chapter after the series title

**Files:**
- Modify: `crates/taiyaku-library/src/rules.rs` (:30-45, :484-485, :511-513, :619-620, a new private method on `Engine`)
- Test: `crates/taiyaku-library/src/rules/tests.rs` (after `rule_four_with_any_deciding_column_edited_gives_a_lone_book_its_series`, :2423), `crates/taiyaku-library/src/derive/chapter_tests.rs` (after `with_matching_off_it_goes_to_the_entry_where_its_volume_is_not_held`, :1570)

**Interfaces:**
- Consumes: `taiyaku_read::{title_end, chapter_number_from}` (Task 1).
- Produces: no new public item. A private `fn read_chapter_after_title(&self, rel_path: &str, resolved: &mut Resolved)` on `Engine`, called once in `resolve_without` between the loop and the O89 reconcile. `Engine::resolve` and `reads_chapter` answer differently only for a name that begins with its series' title.

The check, in order (the design is the first place this exists):
1. `provenance` names a rule for `Field::Chapter`, and the compiled rule with that id is `RuleKind::BuiltinChapter`; else nothing.
2. `resolved.series` is `Some(s)` and `title_end(match_target(rule.match_on, rel_path), s)` is `Some(from)`; else nothing.
3. Clear `resolved.chapter` and its provenance entry; then, if `chapter_number_from(target, from)` gives `c`, `set_number(Field::Chapter, <that rule's id>, c)` (which refuses a non-finite and leaves the chapter unset).

- [ ] **Step 1: Write the failing tests.** In rules/tests.rs, with `rules.truncate(3)` on `the_directory_rule_then_defaults("parent")` where a test needs the directory alone to give the series (no rule 4). `shape_of` takes `&'static str`, so write each path as a literal `const`; a series directory needs two books in it.

| Test | Rules | Paths (dir/name) | Resolve, then assert |
| --- | --- | --- | --- |
| `a_chapter_phrase_in_the_directorys_series_title_is_no_chapter` | truncated | `NGNL/NGNL - v01 (2024).cbz`, `… - v02 (2024).cbz` | v01: series NGNL by rule 1, volume `Some(1.0)`, chapter `None`, `provenance.get(&Field::Chapter) == None` |
| `a_chapter_phrase_in_the_title_rule_four_reads_is_no_chapter` | full | flat `NGNL - v01 (2024).cbz`, `Shape::default()` | series NGNL by rule 4, volume `Some(1.0)`, chapter `None`, no chapter provenance |
| `a_chapter_after_the_series_title_is_the_chapter` | full | `NGNL/NGNL - c004.cbz`, `NGNL/NGNL - c005.cbz` | c005: series NGNL by rule 1, chapter `Some(5.0)` by rule 3, volume `None` |
| `a_volume_and_chapter_after_the_series_title_read_as_before` | full | `Kaguya-sama wo Kataritai/Kaguya-sama wo Kataritai - v02 c029.cbz`, `… - v02 c030.cbz` | c029: volume `Some(2.0)`, chapter `Some(29.0)` by rule 3 |
| `a_name_not_beginning_with_its_series_title_reads_as_before` | truncated | `Eastern Union Arc/NGNL - v01 (2024).cbz`, `… - v02 (2024).cbz` | v01: series `Eastern Union Arc`, chapter `Some(2.0)` by rule 3 |
| `a_regex_chapter_capture_inside_the_title_is_kept` | full, plus `rule(5, "regex", r"Chapter (?<chapter>\d+)", "name")` | the NGNL v01, v02 | v01: chapter `Some(2.0)` by rule 5 |
| `the_series_title_is_matched_ignoring_case` | truncated | `NGNL/no game no life chapter 2 - eastern union arc - v01 (2024).cbz`, v02 alike | v01: series NGNL, chapter `None` |
| `a_marker_inside_a_word_after_the_title_stays_no_marker` | truncated | `Foo/Fooc5 - Chapter 2.cbz`, `Foo/Fooc6 - Chapter 3.cbz` | the first: series `Foo`, chapter `Some(2.0)` |
| `a_qualifying_directory_does_not_hide_the_title_the_name_begins_with` | full | `NGNL (Digital)/NGNL - v01 (2024).cbz`, `… - v02 (2024).cbz` | v01: series `NGNL (Digital)` by rule 1, volume `Some(1.0)`, chapter `None` |

"By rule N" means `provenance[&Field::…] == N`. `NGNL - v01 (2024).cbz` abbreviates `No Game No Life Chapter 2 - Eastern Union Arc - v01 (2024).cbz`.

In derive/chapter_tests.rs:

```rust
#[test]
fn the_volumes_of_a_series_with_a_chapter_in_its_title_are_volumes() {
    let names = ["v01 (2024)", "v02 (2024)", "v03 (2026)"].map(|v| format!("{NGNL} - {v}.cbz"));
    for matching in [true, false] {
        // tempdir per run; archives(tree, &[NGNL/<name>…], 2); Library::open_in_memory;
        // scanned_root(&conn, tree, None); set_match_by_content(&conn, root.libraries[0], matching);
        // derive::derive(&conn)
        assert_eq!(
            held_files(&conn),
            [
                held(&names[0], "member", "raw", Some(1.0), false),
                held(&names[1], "member", "raw", Some(2.0), false),
                held(&names[2], "member", "raw", Some(3.0), false),
            ],
            "matching {matching}"
        );
        assert!(entry_of(&conn, NGNL).is_empty(), "matching {matching}");
    }
}
```

- [ ] **Step 2: Run them red** — `cargo test -p taiyaku-library --lib -- rules:: derive::chapter_tests:: --test-threads=8 >| $EV/task2-red.log 2>&1`. Expected failures: the five that want no chapter (`directorys_series_title`, `rule_four_reads`, `matched_ignoring_case`, `qualifying_directory`, `the_volumes_of_a_series…`, each reading 2) and `a_chapter_after_the_series_title_is_the_chapter` (2, not 5); the other four pass already, as goal 3 says they should. This run is the watch for defect "the check is never called".

- [ ] **Step 3: Implement** the check and its call. Docs in the same step: a module-doc paragraph after the lone-book exception (rules.rs:37-45) saying what the third exception does and why it runs after every rule and before O89's reconcile; `resolve`'s doc names three exceptions (:484-485); `reads_chapter`'s doc (:511-513) says it now reads the series the rules give with no shape, so a title only the directory gives is not skipped there, and why that is enough for its one caller.

- [ ] **Step 4: Run them green** — the Step 2 command into `$EV/task2-green.log`; all pass.

- [ ] **Step 5: Watch each test fail on its defect**, one at a time on the finished code:
  - the check moved into the `RuleKind::BuiltinChapter` arm, against the series as it stands at that rule: `a_chapter_phrase_in_the_title_rule_four_reads_is_no_chapter` reads 2.
  - re-read from the name's start (`chapter_number(target)`): `a_chapter_after_the_series_title_is_the_chapter` reads 2.
  - clear without re-reading: `a_volume_and_chapter_after_the_series_title_read_as_before` reads no chapter.
  - the title found anywhere in the name (a lower-cased `find` in place of `title_end`): `a_name_not_beginning_with_its_series_title_reads_as_before` reads no chapter.
  - the kind test dropped: `a_regex_chapter_capture_inside_the_title_is_kept` reads no chapter.
  - an exact-case compare in `title_end`: `the_series_title_is_matched_ignoring_case` reads 2.
  - re-read from the text after the title alone (`chapter_number` on the tail): `a_marker_inside_a_word_after_the_title_stays_no_marker` reads 5.
  - the call moved after O89's reconcile: `a_qualifying_directory_does_not_hide_the_title_the_name_begins_with` reads 2.

- [ ] **Step 6: Task close-out**, then commit `rules.rs`, `rules/tests.rs`, `derive/chapter_tests.rs`: "Read a chapter after its series title in the rules (O836)".

---

### Task 3: Placing a loose chapter after its series title

**Files:**
- Modify: `crates/taiyaku-library/src/chapter_entry.rs:28-52`, `crates/taiyaku-library/src/derive.rs:2591-2597`
- Test: `crates/taiyaku-library/src/chapter_entry/tests.rs` (beside the `place_of("c012.cbz", Some(13.0))` test, :60), `crates/taiyaku-library/src/derive/chapter_tests.rs` (after Task 2's test)

**Interfaces:**
- Consumes: `taiyaku_read::{title_end, read_chapter_name_from}` (Task 1).
- Produces: `pub(crate) fn place_in(file_name: &str, series: Option<&str>, declared: Option<f64>) -> Place`: `declared` wins as in `place_of`; otherwise the place `read_chapter_name_from(file_name, from)` gives, `from` being `title_end(file_name, series)` or 0 when there is no series or the name does not begin with it. `place_of(file_name, declared)` becomes `place_in(file_name, None, declared)`. `classify` calls `place_in(&chapter_name(&entry.rel_path, root), series.as_deref(), declared)`.

- [ ] **Step 1: Write the failing tests**

chapter_entry/tests.rs:

```rust
#[test]
fn a_place_is_read_after_the_series_title_its_name_begins_with() {
    let name = &format!("{NGNL} - c005.cbz");
    let fifth = Place::Numbered { number: 5.0, extra: false };
    assert_eq!(place_in(name, Some(NGNL), None), fifth);
    assert_eq!(place_in(name, Some(&NGNL.to_lowercase()), None), fifth);
    assert_eq!(place_in(name, Some("Eastern Union Arc"), None), Place::Numbered { number: 2.0, extra: false });
    assert_eq!(place_in(name, None, None), place_of(name, None));
    assert_eq!(place_in(name, Some(NGNL), Some(7.0)), Place::Numbered { number: 7.0, extra: false });
}
```

derive/chapter_tests.rs:

```rust
#[test]
fn a_loose_chapter_of_a_series_with_a_chapter_in_its_title_is_placed_by_its_own_number() {
    let names = ["c004", "c005"].map(|c| format!("{NGNL} - {c}.cbz"));
    // archives NGNL/<name> under a tempdir, 2 pages each; let (library, _root) = derived(tree)
    assert_eq!(entry_of(&conn, NGNL), names);
    assert_eq!(chapter_of(&conn, &names[0]), (Some(4.0), Some("filename".to_string())));
    assert_eq!(chapter_of(&conn, &names[1]), (Some(5.0), Some("filename".to_string())));
}
```

- [ ] **Step 1b: A stale filename-sourced chapter.** Read where `classify`'s `declared` comes from (derive.rs:3398-3430, `write_chapters` :5332-5385, fold.rs:275). If a `chapter_source = 'filename'` value can reach `declared`, add `a_rederive_does_not_keep_a_chapter_read_from_the_title` to derive/chapter_tests.rs: derive the two NGNL chapter files and the three volumes, set every member's `chapter_declared = 2.0, chapter_source = 'filename'` by SQL (what the old reading wrote), derive again, and assert per file the Task 2 and Task 3 results (volumes 1 to 3 held as volumes, c004 and c005 at 4 and 5). If it cannot, write the reason with file:line in the task report and add no test.

- [ ] **Step 2: Run them red** — `cargo test -p taiyaku-library --lib -- chapter_entry:: derive::chapter_tests:: --test-threads=8 >| $EV/task3-red.log 2>&1`. Expected: does not compile (`place_in`); with the place test commented out, the derive test fails with chapter 2 for both, which is the watch for "`classify` still reads the whole name".

- [ ] **Step 3: Implement** `place_in`, `place_of`'s delegation and the `classify` call. `place_of`'s doc and `place_in`'s say which callers read the whole name and why the entry's own placing skips the title.

- [ ] **Step 4: Run them green** into `$EV/task3-green.log`.

- [ ] **Step 5: Watch** `a_place_is_read_after_the_series_title_its_name_begins_with` fail with `place_in` ignoring `series` (reads 2), and the derive test fail with `classify` passing `None` (chapters 2 and 2).

- [ ] **Step 6: Wider checks** — the frozen readers (Task 1 Step 5) into `$EV/task3-frozen.log`; the corpus checks, `TAIYAKU_CORPUS=/home/davey/projects/taiyaku/corpus cargo test -p taiyaku-library --lib -- corpus:: --test-threads=1 >| $EV/task3-corpus.log 2>&1`; all pass.

- [ ] **Step 7: Task close-out**, then commit `chapter_entry.rs`, `chapter_entry/tests.rs`, `derive.rs`, `derive/chapter_tests.rs`: "Place a loose chapter after its series title (O836)".

---

### Task 4: Real names, before and after

Every name in the NAS listings, the 5c-2 Tachidesk names, the corpus and manga-test, resolved under the seeded rules on the branch's base and on the branch, diffed per entry. Evidence in `$EV/real-names/`.

**Files:**
- Modify: `docs/notes.md` (a new section at the end, after `## O851: …`)
- Uncommitted: `crates/taiyaku-library/src/derive/tests.rs` (an appended scratch test, reverted)

**Interfaces:**
- Consumes: `chapter_entry::place_in` (Task 3) on the branch; `chapter_entry::place_of` on the base.

- [ ] **Step 1: Commit the prediction first.** Append `## O836: a chapter phrase in a series title (<local date>)` to `docs/notes.md`: one or two sentences on the rule, then this line, word for word: "**Prediction, written before the run:** across every listing, only the three `No Game No Life Chapter 2 - Eastern Union Arc - vNN` files change, each from chapter 2, placed as 2, to no chapter and numberless; no other entry changes its series, volume, chapter or place." Commit `docs/notes.md` alone, "Notes: O836's real-name prediction"; write the commit's UTC time to `$EV/real-names/prediction-time.txt`.

- [ ] **Step 2: Listings.** `$EV/real-names/listings.tsv`, one `<label>\t<absolute path of a listing>` per root, every listing one root-relative path per line:
  - `nas-<Name>`: the seven `/home/davey/.local/state/agents/taiyaku/content-chapters-5c/corpus-regression/nas-names-*.txt`, used where they are.
  - `tachidesk`: `/home/davey/.local/state/agents/taiyaku/content-chapters-5c2/evidence/real/names.txt`.
  - `corpus-<dir>`: for each top-level directory of `/home/davey/projects/taiyaku/corpus`, `incoming` included, `find <dir> -type f -printf '%P\n' | LC_ALL=C sort` into `$EV/real-names/listings/`.
  - `manga-test-<dir>`: the same for `/home/davey/temp/manga-test/{Books,Chapters,Comics,Raw,Tachidesk,Volumes}`.

- [ ] **Step 3: The harness**, a `#[test] #[ignore] fn scratch_o836_real_names()` appended to `derive/tests.rs`; save its two versions as `$EV/real-names/harness-base.rs` and `harness-branch.rs`. It reads `O836_LISTINGS` (the TSV) and writes `O836_OUT`:
  - Entries per listing: a path ending, in any case, in `.cbz .cbr .zip .rar .7z .cb7 .epub .pdf` is one; a path ending in `.jpg .jpeg .png .webp .gif .avif .jxl` makes its parent directory one folder entry (none at the top level); anything else is skipped and counted.
  - The listing's `Shape::of` over its entries, formats as `rules/tests.rs`'s `shape_of` gives them (`"epub-reflow"` for `.epub`, `"zip"` for any other file) and `"dir"` with the folder's image count as its pages; no nested roots.
  - Rules: `crate::rules::Engine::load` on a fresh `Library::open_in_memory()`, complaints asserted empty; a `scan::Root` with nothing configured, as `rules/tests.rs`'s `root()` builds.
  - One line per entry, sorted: `label\trel_path\tseries\tvolume\tchapter\tplace`, `-` for none, place the `{:?}` of `place_of(name, None)` (base) or `place_in(name, resolved.series.as_deref(), None)` (branch), `name` the entry's last path part. Per listing, print the entry and skipped counts.

- [ ] **Step 4: Base run.** `git -C $W worktree add --detach /home/davey/.local/state/agents/taiyaku/o836-chapter-in-title/scratch/base-wt $(git -C $W merge-base HEAD origin/main)`; append `harness-base.rs` there; run `cargo test -p taiyaku-library --lib -- --ignored --exact derive::tests::scratch_o836_real_names --test-threads=1` from that worktree with `CARGO_TARGET_DIR=/home/davey/.local/state/agents/taiyaku/o836-chapter-in-title/scratch/target-base`, `O836_OUT=$EV/real-names/base.tsv`, log `$EV/real-names/base.log`.

- [ ] **Step 5: Branch run.** The same in `$W` (its own target) with `harness-branch.rs`, into `branch.tsv` and `branch.log`.

- [ ] **Step 6: Revert.** `git -C <tree> checkout -- crates/taiyaku-library/src/derive/tests.rs` in both; `git -C $W status --short` is empty. Leave `scratch/base-wt` and `scratch/target-base` in place and list them in `/home/davey/.local/state/agents/taiyaku/o836-chapter-in-title/handoff.md` for closeout; removing them is a delete the owner approves.

- [ ] **Step 7: Diff and judge.** `diff $EV/real-names/base.tsv $EV/real-names/branch.tsv >| $EV/real-names/diff.txt` (exit 1 when they differ). Both files hold the same entries (equal line counts). If any line beyond the prediction's differs, stop and send the lines to the controller; do not change code to fit.

- [ ] **Step 8: Notes.** Finish the section: what ran (the listings by source, names only, the harness's entry rule), the result against the prediction, the "Decided here" limits, and that the evidence is local-only under the state directory. Keep figures to the entries resolved and the entries changed. Commit `docs/notes.md`: "Notes: O836's real-name result".

---

### Task 5: Close O836 and run the gate

**Files:**
- Modify: `docs/status.md`, `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md:339-345`, `docs/superpowers/specs/2026-12-11-chapter-in-series-title-design.md:3`

- [ ] **Step 1: status.md, the close ritual.** Model it on O837's close in #398 (`git -C $W show 529c28ea -- docs/status.md`):
  - O836's row (status.md:2307): `[x]`, a bold `Closed <date>: …` lead in O837's row form stating the rule, the original text kept; the row still has exactly six `|`.
  - The "are now closed — … — leaving …" sentence, the head-of-section count word and the `What remains:` line (status.md:8911, the count word wraps) rebuilt from the table: `grep -c '^| O[0-9]'` and `grep -c '^| O[0-9]* | \[x\]'`, never by editing a number in place.
  - The Rust test count at both sites (`Six crates, N tests`, status.md:185, and `of the N are standing`, :274): the branch adds 16 `#[test]` fns (check: `git -C $W diff origin/main...HEAD -- '*.rs' | grep -c '^+#\[test\]'`); the gate's `status-test-count` step confirms the figure.
  - A paragraph in the form of the newest `**The PR that closes O…` paragraph (grep it): what changes in two or three sentences, that it closes O836 and opens nothing, and the limits in one sentence pointing at the notes.
  - Grep the bare `O836` across `docs/` and `web/src/` and read every hit; historical narrative stays as written.

- [ ] **Step 2: The chapters design §1.** After its first bullet (:339-345, "A file or image folder whose name gives a chapter number is a chapter…"), one bullet: a chapter phrase inside the series' own title is the title's, and the name is read from after the title (O836, `2026-12-11-chapter-in-series-title-design.md`). Wrap at the file's width.

- [ ] **Step 3: This design's Status line** records its approval; take the date from the controller.

- [ ] **Step 4: The gate** (Global Constraints). Expected: the `all green` line and `exit 0`. On a red, send the failing step and its log lines to the controller.

- [ ] **Step 5: Commit** the three docs: "Close O836 in the docs".
