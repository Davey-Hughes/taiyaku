# Alias view Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let the match experiment read the real library under its committed, aliased paths through a directory of links, and refuse any library root that is not such a view.

**Architecture:** A new test-only module, `match_experiment/alias_view.rs`, aliases names by the rule the committed paths follow, builds the view, checks it against every committed path and writes a marker last. The three library variables then require that marker. Tasks 5 and 6 run locally with the local alias table and change nothing the repository holds but one notes section.

**Tech Stack:** Rust, test code only (`match_experiment` is `#[cfg(test)]` in `main.rs`); `serde_json`, `sha2`, `taiyaku_read::test_support::TempDir`, `std::os::unix::fs::symlink`.

**Spec:** `docs/superpowers/specs/2026-12-21-alias-view-design.md`

## Global Constraints

- The alias table is local configuration, like the corpus `TAIYAKU_CORPUS` names: code, tests, docs, commit messages and a run's output hold none of the names it replaces, no home path and no host. Tests use invented strings such as `Ab`, `Abc`, `bc`.
- The alias rule is the one the committed paths follow: exact case; one scan from the left; at each place, the longest find that matches there; replaced text is not scanned again.
- The builder never deletes or overwrites: the view path must not exist.
- The marker is `.taiyaku-alias-view`, written after everything else.
- Ordinary tests and CI set none of these variables, and nothing they run changes.
- Say "directory", never "folder". Comments say why, with no history (`scripts/check-comments.mjs`).
- Every new test is watched failing against the defect it names, applied by hand.

## Review Focus

1. **A map saved with Windows line ends.** Every find would end in `\r` and match nothing, so a view would alias nothing. The parse refuses a `\r` (Task 1).
2. **A name that is not UTF-8.** Aliasing works on bytes, so such a name is still aliased and is never altered by a lossy conversion (Task 1).
3. **A symlink inside the library,** possibly a loop. The builder links it as it is and never descends into it (Task 2).
4. **A view placed inside the library, or the library given as a view.** Each would make the builder read its own output, so it refuses both (Task 2).
5. **Every path of one committed file missing,** because that data was measured on another library (the print members). The check says so in one line per file rather than listing hundreds of paths (Task 3).

---

### Task 1: The alias rule

**Files:**
- Create: `crates/taiyaku-cli/src/match_experiment/alias_view.rs`
- Create: `crates/taiyaku-cli/src/match_experiment/alias_view/tests.rs`
- Modify: `crates/taiyaku-cli/src/match_experiment.rs:61-71` (add `mod alias_view;` to the module list)

**Interfaces:**
- Produces: `pub(super) struct AliasMap`; `AliasMap::parse(text: &str) -> Result<AliasMap, String>`; `AliasMap::alias(&self, name: &[u8]) -> Vec<u8>`; `AliasMap::changes(&self, name: &[u8]) -> bool`.

- [ ] **Step 1: Write the failing tests** in `alias_view/tests.rs`, with the map `"Ab\tX\nAbc\tY\nbc\tZ\nbcd\tQ\n"`:
  - `the_longest_find_at_a_place_wins`: `alias(b"Abcd") == b"Yd"`
  - `the_leftmost_place_wins_over_a_longer_find_later`: `alias(b"Abcd")` is `b"Yd"`, not `b"AQ"`; `alias(b"xbcd") == b"xQ"`; and with the map `"Ab\tX\nbcde\tQ\n"`, where the later find is the longer, `alias(b"Abcde") == b"Xcde"`
  - `replaced_text_is_not_scanned_again`: with the map `"Ab\tbc\nbc\tZ\n"`, `alias(b"Ab") == b"bc"`
  - `case_must_match`: `alias(b"ABC") == b"ABC"`
  - `a_name_that_is_not_utf8_is_aliased`: `alias(b"\xffAb") == b"\xffX"`
  - `changes_says_whether_a_name_would_change`: true for `b"zAb"`, false for `b"zz"`
  - `the_parse_refuses`, each `Err`: a line without exactly one tab; an empty find; the same find twice; a `\r` anywhere; a map with no pair. Lines starting with `#` and blank lines are skipped.
- [ ] **Step 2:** Run `cargo test -p taiyaku-cli --bin taiyaku match_experiment::alias_view`. Expected: does not compile, or FAIL.
- [ ] **Step 3: Implement `AliasMap` in `alias_view.rs`.** Keep the finds sorted longest first. `alias` walks the bytes: at each place it takes the first (longest) find that matches there, copies its replacement and moves past it; otherwise it copies one byte and moves on.
- [ ] **Step 4:** Run the same command. Expected: PASS. Then apply each defect by hand and watch its test fail: shortest first; matching ignoring case; rescanning the output; skipping `\r`.
- [ ] **Step 5: Commit** "Alias a name as the committed paths do".

### Task 2: Building the view

**Files:**
- Modify: `crates/taiyaku-cli/src/match_experiment/alias_view.rs`
- Test: `crates/taiyaku-cli/src/match_experiment/alias_view/tests.rs`

**Interfaces:**
- Consumes: `AliasMap` (Task 1).
- Produces: `pub(super) enum Node { Link { name: OsString, target: PathBuf }, Dir { name: OsString, children: Vec<Node> } }`; `plan(source: &Path, map: &AliasMap) -> Result<Vec<Node>, String>`; `build(view: &Path, nodes: &[Node]) -> Result<Counts, String>`; `pub(super) struct Counts { pub directories: usize, pub links: usize, pub aliased: usize }`; `pub(super) const MARKER: &str = ".taiyaku-alias-view";`.

Rules for `plan`, entries in name order:
- A file, or a symlink of any kind, becomes a `Link` to its source path under its aliased name. A symlink is never descended into: check with `symlink_metadata`.
- A directory becomes a `Link` under its aliased name when no name below it changes; otherwise a `Dir` whose children are planned the same way.
- Two entries of one directory with the same aliased name refuse. So does a source root that holds `MARKER`.

`build` creates `view` with `create_dir`, not `create_dir_all`, so an existing path refuses. It never writes `MARKER`.

- [ ] **Step 1: Write the failing tests**, each in a `TempDir`, with the map `"Ab\tXy\n"`:
  - `a_directory_with_no_change_below_is_one_link`: source `keep/a.cbz` gives one `Link` named `keep`.
  - `a_changed_name_below_makes_a_real_directory`: source `s/Ab 1/v01.cbz` gives `Dir s` › `Link "Xy 1"`; after `build`, `view/s/Xy 1/v01.cbz` reads the source file's bytes.
  - `a_symlink_in_the_source_is_linked_not_entered`: source `loop` → `.` (a loop) plus `Ab.cbz`; `plan` returns, and `loop` is a `Link`.
  - `two_names_that_alias_to_one_refuse`: source `Ab` and `Xy` → `Err` that names the directory.
  - `a_view_of_a_view_refuses`: a source root holding `MARKER` → `Err`.
  - `build_refuses_an_existing_path`: `build` into an existing directory → `Err`, and its contents are unchanged.
  - `build_counts`: directories, links and aliased names for the second case are `1, 1, 1`.
- [ ] **Step 2:** Run `cargo test -p taiyaku-cli --bin taiyaku match_experiment::alias_view`. Expected: FAIL.
- [ ] **Step 3: Implement `Node`, `plan`, `build`, `Counts` and `MARKER`.**
- [ ] **Step 4:** Run it. Expected: PASS. Watch each fail by hand: descend into symlinks (the loop test then fails: the walk ends in an error once the path resolves through too many links); drop the collision check; `create_dir_all`.
- [ ] **Step 5: Commit** "Build a view of a library with aliased names".

### Task 3: The build run and its check of committed paths

**Files:**
- Modify: `crates/taiyaku-cli/src/match_experiment/alias_view.rs`
- Test: `crates/taiyaku-cli/src/match_experiment/alias_view/tests.rs`

**Interfaces:**
- Consumes: `plan`, `build`, `Counts`, `MARKER` (Task 2); `super::sample`, `super::SAMPLE`, `super::refuse_unusable`, `super::put` from `match_experiment.rs`.
- Produces: `committed_paths() -> Vec<(&'static str, Vec<String>)>`, one entry per committed file, named by its path under `match_experiment/`; `missing(view: &Path, paths: &[String]) -> Vec<String>`; `report(view: &Path) -> String`; the test `build_alias_view`.

`committed_paths` reads, with `include_str!` and private `Deserialize` structs that take only the fields named here:
- `path` from `manifest.json` (under `members`), `chapter_test/members.json`, `volume_test/members.json` and `print_test/members.json`;
- `a` and `b` from `print_test/o767_pairs.json`, `chapter_test/control_pairs.json` and `volume_test/control_pairs.json`;
- the path field of `sample(SAMPLE)`, under the name `nas_sample.txt`.

Each file's paths are deduplicated, in first-seen order. `missing` keeps the paths for which `view.join(p).exists()` is false; a dangling link counts as missing.

`report` gives one line per file, `<file>\t<present> of <total>`. A file with none present gets the line `<file>\tnone present: measured on another library` and lists no paths. Otherwise each missing path follows its file's line, indented.

`build_alias_view` skips with a line on stderr when `TAIYAKU_ALIAS_MAP` is unset. Otherwise:
- `TAIYAKU_ALIAS_MAP` must be an absolute path to a file.
- `TAIYAKU_ALIAS_SOURCE` must pass `refuse_unusable`.
- `TAIYAKU_ALIAS_VIEW` must be absolute, with an existing parent, and must not exist.
- It refuses a view whose canonical parent is inside the canonical source.
- Then it plans, builds, prints the counts and the report, and writes `MARKER` last: the map's sha256 as hex, the three counts and the report.

- [ ] **Step 1: Write the failing tests:**
  - `committed_paths_covers_every_file`: the eight names above are present, each with at least one path.
  - `missing_counts_a_dangling_link`: in a `TempDir`, a link to a removed file is listed.
  - `a_file_with_nothing_present_is_one_line`: `report` over an empty `TempDir` holds `print_test/members.json\tnone present` and no line that starts with whitespace below it.
  - `a_view_inside_its_source_refuses`: test the pure check `inside(view_parent: &Path, source: &Path) -> bool` on two cases.
- [ ] **Step 2:** Run `cargo test -p taiyaku-cli --bin taiyaku match_experiment::alias_view`. Expected: FAIL.
- [ ] **Step 3:** Implement `committed_paths`, `missing`, `report`, `inside` and `build_alias_view`.
- [ ] **Step 4:** Run it. Expected: PASS, and `build_alias_view` prints its skip line. Watch the dangling-link and one-line tests fail by hand.
- [ ] **Step 5: Commit** "Check a new view against every committed path".

### Task 4: The guard, nas_timing's mount, and the docs

**Files:**
- Modify: `crates/taiyaku-cli/src/match_experiment.rs`: `material` (:86), `nas_root` (:591), `nas_timing` (:759-777), and the module's variable list (:16-18)
- Modify: `crates/taiyaku-cli/src/match_experiment/volume_test/reproduce.rs:283` (`TAIYAKU_O340_LIBRARY`)
- Modify: `AGENTS.md`, under "Build and test"
- Test: `crates/taiyaku-cli/src/match_experiment/tests.rs`, beside the tests of `unusable` (:1006) and `nas_root` (:4643)

**Interfaces:**
- Consumes: `alias_view::MARKER`.
- Produces: `unaliased(var: &str, value: &str, has_marker: bool) -> Option<String>`; `refuse_unaliased(var: &str, value: &str)`, which panics with `unaliased`'s message; `first_present(root: &Path, entries: &[(&str, &str)]) -> PathBuf`.

`refuse_unaliased` runs right after the existing usability check for `TAIYAKU_MATCH_LIBRARY` in `material`, `TAIYAKU_MATCH_NAS_ROOT` in `nas_root`, and `TAIYAKU_O340_LIBRARY` in the O340 test. The message says that the root has no `.taiyaku-alias-view`, that the committed paths use aliases for some names, and that `alias_view::build_alias_view` builds a view.

`nas_timing` passes `first_present(&root, &entries)` to `header`, so its mount line names the filesystem the first present entry resolves to, and `root` when none is present. `header` already canonicalizes.

- [ ] **Step 1: Write the failing tests:**
  - `a_root_without_the_marker_is_refused`: `unaliased("TAIYAKU_MATCH_LIBRARY", "/abs", false)` names the variable and `.taiyaku-alias-view`; `unaliased(.., true) == None`.
  - `nas_root_refuses_a_root_without_the_marker`: a `TempDir` with no marker passed to `nas_root` panics (`catch_unwind`, as the existing `nas_root` test does); with the marker it returns the root.
  - `first_present_skips_what_is_missing`: entries `[("c", "gone"), ("c", "here")]`, with only `here` existing, give `root/here`; with none existing, `root`.
- [ ] **Step 2:** Run `cargo test -p taiyaku-cli --bin taiyaku match_experiment::tests`. Expected: FAIL.
- [ ] **Step 3:** Implement them and wire the three calls.
- [ ] **Step 4:** Run it. Expected: PASS. Watch the refusal test fail with the check removed from `nas_root` by hand.
- [ ] **Step 5: Docs.**
  - The module's list of variables: each library root is an alias view. Add the builder's three variables, saying what each takes, not what the map holds.
  - AGENTS.md, one bullet: the match experiment reads a real library only through an alias view (`match_experiment/alias_view.rs`), never the library itself, and refuses a root without one.
- [ ] **Step 6:** Run the full gate through the project's gate wrapper. Expected: `all green, except NOT MEASURED:` and the corpus checks only.
- [ ] **Step 7: Commit** "Refuse a library root that is not an alias view".

### Task 5: The first build, local (the controller)

Uses the local alias table, which is configuration, not repository content.

- [ ] **Step 1:** Derive the two-column map from the table's rows that the experiment's files need. Keep it beside the table, as local configuration.
- [ ] **Step 2:** Run `build_alias_view` over the local test library into a new view directory. Expected: counts printed, the marker written, and every committed file's paths present, except files measured on another library and each missing path explained by a change to the library since it was measured.
- [ ] **Step 3:** With `TAIYAKU_MATCH_LIBRARY` set to the view, run one run that today goes on with a partial set and writes no figure: the print members' draft, or another the report shows fits this library. Expected: every row's directory is found.
- [ ] **Step 4:** The same run with `TAIYAKU_MATCH_LIBRARY` set to the library itself. Expected: it refuses, naming the marker.
- [ ] **Step 5:** Add a short `docs/notes.md` section, "Reading the real library through an alias view": the decision, the spec, and Step 2's per-file counts. Paths are aliased; no root path. Commit.

### Task 6: Evidence and corpus, local (the controller), then the branch's last gate

- [ ] **Step 1:** For each local evidence directory of the match experiment that holds a name from the table, move the original to a local backup and put a copy aliased by the same rule in its place. Expected: the seven pinned score files match their committed digests; `the_frozen_bars_are_their_own_arithmetic` and the volume digest tests pass with the evidence variables set to the copies.
- [ ] **Step 2:** Give the one corpus directory the code names by an alias that name.
- [ ] **Step 3:** Run the full gate with `TAIYAKU_CORPUS` set. Expected: `all green`, with no corpus check left out.
- [ ] **Step 4:** Whole-branch review, then the PR.
