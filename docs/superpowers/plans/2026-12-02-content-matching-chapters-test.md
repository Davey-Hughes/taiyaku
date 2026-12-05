# Content Matching PR 5a: the Chapters Test Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Measure, on 1,254 held-out chapters that no measurement has scored but for ten the 2026-08-13 credit survey aligned, whether the chapter-in-volume rule, the copy rule and approach B's placement by number, each frozen on dev, may apply automatically from PR 5e on.

**Architecture:** A new `chapter_test` module in the `#[cfg(test)]` harness `match_experiment`, beside `volume_test`. It reads every name as §1 reads it, takes truth from names and from contents pages the owner confirms, scores three families of pairs on PR 1's C, and simulates §4's placement. It freezes the bars on dev in `chapter_test/bars.json` before it fingerprints any held-out file. Nothing in the product changes.

**Tech Stack:** Rust: the harness's `manifest`, `features`, `rule`, `score`, `lookup`, `sheet`, `held_out` and `volume_test`; `rayon`, `serde_json` and `sha2`, already dependencies of `taiyaku-cli`; `taiyaku_read::naming` for main's readings. zsh, `ssh` and `rsync` for the copy.

**Spec:** `docs/superpowers/specs/2026-12-02-content-matching-chapters-test-design.md` (the 5a design: material, truth, each line's bar and pass rule), under `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` ("PR 5a: measure first", §1, §3, §4, §5). "§N" below is a section of the PR 5 design.

## Global Constraints

**Order of work. This is the point of the measurement.**

- No member of a held-out series is fingerprinted, scored or given a print in a lookup index before the commit that freezes `chapter_test/bars.json` (Task 9). That includes smoke runs. Before that commit, held-out files are read in two ways only: by `read_dir` for their names, and by `truth_extract`, which decodes the first 12 pages of the truth sheet's volumes into JPEGs to transcribe. The pre-registration and the result disclose the second.
- The held-out series keys are `chainsaw-man`, `dandadan`, `ruridragon`, `tongari`, `frieren`, `spy-x-family`, `grand-blue`, `maoujou`, `ore-dake`, `kobayashi-iruru` and `kaguya-kataritai`. Every other member is dev. A pair is held out when either member is (`manifest::split_of`).
- Tests before the freeze use synthetic data or dev members only.
- After the freeze, no commit touches `chapter_test/bars.json`. No commit touches `crates/`, `Cargo.toml` or `Cargo.lock` either, except a commit holding `chapter_test/verdicts.json` alone. A low score is reported, never adjusted, and no bar moves after a held-out score.

**Rulings and values, not to be reopened.**

- The gap is `rule::GAP` (0.15). A chapter under `rule::MIN_CHAPTER_SLOTS` (8) slots is never automatic. A round holds at most `score::ROUND` (40) pairs. A chapter has `lookup::LEADERS` (3) leaders, and P2 is read against PR 1's 90%. The harness computes every bar; no code or test hardcodes a bar's value.
- Two folders are one series when copies at or above the copy bar cover at least 2 different numbers (`bars::LINK_NUMBERS`). Line 6 allows 0 wrong placements by number (`bars::WRONG_PLACEMENTS`).
- Rounds work as in PR 1 (`docs/notes.md:27963-27979`). "Can't tell" and no answer count as different. Labelled negatives scoring at least `rule::SHOWN_NEGATIVE` (0.5) are shown as well. A labelled negative is relabelled only on "same drawings", and every relabel is counted. A held-out pass that needs a relabel is reported as "passes after N relabels".
- A line passes only if it passes on both dev and held out.
- The outcome, in the PR 5 design's words: "A rule that passes may apply automatically from 5e on. If the chapter-in-volume rule fails, anchors stay suggestions and placement comes back to the owner before 5e is planned. If the copy rule fails, chapters with one number are all shown (controller's call 3) and copies link no series. If line 6 fails, 5e places no chapter by number: a chapter the pages do not place goes to the chapter entry, as under approach A, and the owner is told (§4)."
- No product change. `git -C $WT diff --stat main...HEAD -- crates/` lists only paths under `crates/taiyaku-cli/src/match_experiment`. PR 1's `bars.json` and `manifest.json`, and O340's `volume_test/bar.json` and `volume_test/members.json`, do not change. `volume_test`'s standing tests pass unchanged. Reusing a `volume_test` item only widens its visibility to `pub(in crate::match_experiment)`.
- The NAS is read-only. It runs `find`, `stat` and `du`, and rsync only as the sending side. Never write, move, chmod or delete there.

**Paths and commands.** Every command uses absolute paths, because `cd` is zoxide in this shell: use `git -C`, `--manifest-path` and `env -C`.

```sh
WT=/home/davey/projects/taiyaku/.claude/worktrees/content-chapters
EV=/home/davey/projects/taiyaku/.superpowers/sdd/content-chapters-test-evidence
PR1=/home/davey/projects/taiyaku/.superpowers/sdd/content-matching-evidence
LIB=/home/davey/temp/manga-test
NAS=root@192.168.1.69
SRC='/mnt/user/media 1/Manga'
```

- **Standing tests:** `CARGO_TARGET_DIR=$WT/target cargo test --manifest-path $WT/Cargo.toml -p taiyaku-cli match_experiment::chapter_test -- --test-threads=8 >| $EV/logs/standing.log 2>&1`. Judge by the command's exit status, then read the `test result:` line with `grep -a`.
- **A gated test `<name>`**, one at a time, in release, into its own log:

```sh
TAIYAKU_MATCH_LIBRARY=$LIB TAIYAKU_MATCH_EVIDENCE=$EV TAIYAKU_MATCH_PR1_EVIDENCE=$PR1 \
CARGO_TARGET_DIR=$WT/target RAYON_NUM_THREADS=8 \
cargo test --manifest-path $WT/Cargo.toml --release -p taiyaku-cli \
  match_experiment::chapter_test::<name> -- --exact --nocapture --test-threads=8 >| $EV/logs/<name>.log 2>&1
```

  The log must hold `running 1 test`. O340's first launch used a mistyped filter, matched no test and exited 0.
- **The gate:** `env -C $WT -u TAIYAKU_CORPUS -u TAIYAKU_MATCH_LIBRARY CARGO_TARGET_DIR=$WT/target NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| $EV/logs/gate-<task>.log 2>&1`. It passes when the command exits 0 and the log ends in exactly `all green, except NOT MEASURED:` and `  - standing corpus checks (TAIYAKU_CORPUS unset)`. Quote that line in the report, and never pipe the gate through `tail`. Before the first gate, copy the main checkout's `web/node_modules` into the worktree; never symlink it. Each new `#[test]` changes both figures in `docs/status.md` ("Six crates, N tests" and "Twenty-six of the N are standing checks"), and `scripts/status-test-count.mjs` names the right count.

**Code and shell rules.**

- A comment says why: the reason, the invariant, what breaks if it changes. History and measurements go in `docs/notes.md`. `node scripts/check-comments.mjs` must pass within `taiyaku-cli`'s budget; move prose to the notes rather than raise the budget. A pedantic cast takes a per-site `#[expect(…, reason = "…")]`.
- The harness writes evidence files create-truncate, each starting with a stamp line or field (`# <test> <UTC time> HEAD <short hash>`), as its existing files do. Evidence lives under `$EV` in the main checkout: never in the repository, under `$LIB` or under `target/`.
- The shell is zsh with noclobber: start a file with `>|`, read logs with `grep -a`, never write `for x in $var`, and never name a variable `path`. `find` is bfs, so capture `2>&1` in an emptiness test. Give each delete its own call, with literal absolute paths.
- Every test that guards a defect is watched failing with that defect applied by hand, then restored (the owner approved this for plans, 2026-11-27). A fixture on which right and wrong give the same result proves nothing.
- `.cargo/mutants.toml` excludes `match_experiment`, so no sweep can reach this code; the hand-applied defects stand in for one. Any sweep that does run goes under `flock /run/user/1000/taiyaku-mutants.lock`, one at a time.
- Parallel agents each take their own worktree and `CARGO_TARGET_DIR`. Never `--amend`. Commit messages carry no AI attribution. After a commit whose message names files, check `git show --stat HEAD`.
- `docs/notes.md` and `docs/status.md` name no branch commit hash, since the squash merge orphans it. The proof of order gives UTC times "on the branch before its squash merge", or commit counts. A rebase rewrites committer times (O340's result), so the freeze's author time goes into `$EV/logs/freeze-commit.txt` as soon as the commit is made. Every figure written into the notes, a row or the PR body is a claim that Task 11 traces to an evidence file, so write fewer. O-numbers are claimed at execution.
- An OWNER step stops with `NEEDS_OWNER` and the absolute path of what the owner is to read. Sheets hold page images: the owner opens them locally (`file://…`), and they are never published.

## Review Focus

1. **A name read wrong.** `VIZ Media_Chapter 8_ Chapter 8 - Volume 2 (1r0n).cbz` must read chapter 8 with hint 2. `(1r0n)` and `(2020)` are not numbers, `c089_extra` is not `c089`, and the scanlator `_a_nonymous_` holds underscores. Pinned by `names_read_as_section_1_says` and `the_number_check_keeps_extras_ranges_and_numberless_apart` (Task 2).
2. **Two sources numbering extras differently.** Tachidesk's `Spy X Family` numbers 91 files from 0.1 to 127.5, and `Chapters/Spy × Family` numbers 9 from c098.1. A pair of one fractional number must stay unlabelled and reach the owner; it must never count as a copy. Pinned by `fractional_copies_stay_unlabelled` (Task 5).
3. **A tie at the top of §4's choice.** A chapter that scores the same against two editions of its own volume anchors right; one that scores the same against a wrong volume fails line 1. Pinned by `a_tie_with_a_wrong_volume_fails` (Task 8).
4. **A volume missing in the middle.** RuriDragon holds raw v03 and v05 and no v04. A chapter between their anchors must go to the entry, never into either volume by number. Pinned by `no_number_placement_across_a_missing_volume` (Task 6).
5. **A held-out file read before the freeze.** A cache entry for a held-out member, left by a smoke run or a reused cache, must stop the held-out run. Pinned by `the_held_out_run_refuses_a_cached_held_out_member` (Task 8).

---

### Task 1: Pre-flight, and the copy from the NAS

**Files:** none in the repository. Evidence: `$EV/copy/` and `$EV/logs/`.

**Interfaces:**
- Produces: the copied directories under `$LIB` (the design's "The copy"), which Task 2 lists by name.

- [ ] **Step 1: OWNER STEP, unless already done.** If the controller has no record that the owner confirmed the design's held-out list, the Tachidesk Kobayashi folder in dev and the five points under "For the owner to confirm", stop with `NEEDS_OWNER` and the design's path.

- [ ] **Step 2: Pre-flight**

Run `rg -n '^\| (O340|O338|O336|O49) \|' $WT/docs/status.md` and read each row. Then run `rg -n -i '^\| O[0-9]+ \| \[x\] \|.*(chapter|tachidesk)' $WT/docs/status.md` and read each closed row's ruling.
Expected: nothing that the design's "Checked against earlier rulings" does not cover. If a row rules otherwise, stop and report it.

- [ ] **Step 3: Record the state before the copy**

Run `mkdir -p $EV/logs $EV/copy`, then `touch $EV/copy/start`, then `stat` `$LIB/library.db` and its `-wal` and `-shm` into `$EV/copy/library-before.txt`. Do not open, copy or hash `library.db`.

- [ ] **Step 4: List the fourteen sources on the NAS**

The sources are the eight `Chapters/` folders, `Chapters/Tachidesk` and the five `Volumes/` folders the design names. Quote each remote path for the remote shell (zsh `${(q)…}`), since the root holds a space and two names hold `×` or two spaces. For each source run `ssh -o BatchMode=yes $NAS "find <quoted path> -type f -printf '%s\t%T@\t%C@\t%P\n'" | sort >| $EV/copy/before-<slug>.tsv`.
Expected: 1,418 files in all: 678 in the Chapters folders (their `cover.jpg` and `cover.png` included), 645 in Tachidesk and 95 in the volumes. Write each source's count to `$EV/copy/counts.txt`. Report any count that differs: the design's figures date from 2026-12-02, and Tachidesk downloads on its own.

- [ ] **Step 5: Copy from the listing**

For each source run `rsync -a -s --files-from=<(cut -f4 $EV/copy/before-<slug>.tsv) "$NAS:<source>/" "$LIB/<destination>/" >| $EV/logs/rsync-<slug>.log 2>&1`, with no `--delete` and no `--remove-source-files`. The destinations are `Chapters/<NAS name>`, `Tachidesk/` (from `Chapters/Tachidesk`) and `Volumes/<NAS name>`.
Expected: each rsync exits 0.

- [ ] **Step 6: Check every copied directory against its listing**

For each, compare `find "$LIB/<destination>" -type f -printf '%s\t%P\n' | sort` with `cut -f1,4 $EV/copy/before-<slug>.tsv | sort` by `diff`.
Expected: exit 0 for all fourteen. Record one line per directory, with its files and bytes, in `$EV/copy/check.txt`.

- [ ] **Step 7: Prove nothing on the NAS changed**

List each source again the same way into `after-<slug>.tsv`, and run `comm -23 before after` for each.
Expected: empty for all fourteen, so every file listed before has the same size, modification time and change time. `comm -13` gives the files added meanwhile: list them in `$EV/copy/added-during-copy.txt`; they are not copied.

Run `find $LIB -newer $EV/copy/start >| $EV/copy/local-newer.txt 2>&1`, and `stat` the three `library.db` files again into `library-after.txt`.
Expected: every path in `local-newer.txt` is a destination, lies inside one, or is `$LIB`, `$LIB/Chapters` or `$LIB/Volumes`. `library-after.txt` matches `library-before.txt` in size, modification time and change time. If not, stop and find out why before going on.

---

### Task 2: Members, and every name read as §1 reads it (line 7)

**Files:**
- Create, under `crates/taiyaku-cli/src/match_experiment/`: `chapter_test.rs`, and `name.rs`, `members.rs`, `members.json`, `names.tsv` and `tests.rs` in `chapter_test/`
- Modify: `match_experiment.rs` (add `mod chapter_test;`); `volume_test.rs` and `volume_test/members.rs` (widen `mod members`, `committed` and `to_manifest` to `pub(in crate::match_experiment)`, and nothing else)

**Interfaces:**
- Consumes: `manifest::{DirRow, Kind, Member, Manifest, Split, ARCHIVES, TABLE, draft_member}`; `volume_test::members::{committed, to_manifest}`; `taiyaku_read::naming::{chapter_number, volume_number_marked}`
- Produces, in `name.rs`:
  - `Reading { number: Option<f64>, extra: bool, range: Option<(f64, f64)>, volume_hint: Option<u32> }` (`Debug`, `PartialEq`). A reading with neither number nor range is a numberless chapter.
  - `read_name(file_name: &str) -> Reading`
  - `same_number(a: &Reading, b: &Reading) -> bool`: both have a number, the numbers are equal and the `extra` marks are equal. Never true for a range or a numberless chapter.
  - `names_tsv(stamp: &str, members: &[Member]) -> String`: for each member, its path, main's `chapter_number` and `volume_number_marked`, the four fields of `read_name`, and `differs` where the two readings disagree on number or volume
- Produces, in `members.rs`:
  - `HELD_OUT: [&str; 11]`, the series keys under Global Constraints
  - `ROWS: [DirRow; 21]`, the table below
  - `draft(library: &Path) -> Result<Vec<Member>, String>`: names only, by `read_dir`. It skips hidden entries and files outside `ARCHIVES` (`cover.jpg`, `cover.png`), sets `chapter` from `read_name`, and leaves `in_volume`, `after_volume` and `truth` empty.
  - `committed() -> Vec<Member>`, parsing `include_str!("members.json")`
  - `manifest() -> Manifest`: PR 1's members without kinds `Issue` and `Collected`, then O340's through `to_manifest`, then `committed()`, each member's split set by `HELD_OUT`, with PR 1's adjudications kept

`ROWS` has kind `Some(Kind::Chapter)` for every chapter folder and `Some(Kind::Volume)` for every volume folder, `ltr: false`, and split held out except for Kobayashi's.

| `dir` (under `$LIB`) | `series` | `franchise` | `edition` |
| --- | --- | --- | --- |
| `Chapters/Grand Blue Dreaming` | `grand-blue` | `grand-blue` | `en-ch` |
| `Chapters/Kaguya-sama wo Kataritai - Fan Translated` | `kaguya-kataritai` | `kaguya` | `en-fan-ch` |
| `Chapters/Maoujou de Oyasumi - Fan Translated` | `maoujou` | `maoujou` | `en-fan-ch` |
| `Chapters/Ore dake Level Up na Ken  - Fan Translated` (two spaces) | `ore-dake` | `ore-dake` | `en-fan-ch` |
| `Chapters/Sousou no Frieren` | `frieren` | `frieren` | `en-ch` |
| `Chapters/Sousou no Frieren - Fan Translated` | `frieren` | `frieren` | `en-fan-ch` |
| `Chapters/Spy × Family` | `spy-x-family` | `spy-x-family` | `en-ch` |
| `Chapters/Tongari Boushi no Atelier` | `tongari` | `tongari` | `en-ch` |
| `Tachidesk/mangas/Comix (EN)/RuriDragon` | `ruridragon` | `ruridragon` | `en-web` |
| `Tachidesk/mangas/Comix (EN)/Witch Hat Atelier` | `tongari` | `tongari` | `en-web` |
| `Tachidesk/mangas/MangaDex (EN)/Kobayashi-san Chi no Maid Dragon - Iruru wa Koi toka Wakarimasen!` | `kobayashi-iruru` | `kobayashi` | `en-web` |
| `Tachidesk/mangas/MangaDex (EN)/Miss Kobayashi's Dragon Maid` (dev) | `kobayashi` | `kobayashi` | `en-web` |
| `Tachidesk/mangas/Mangakakalot (EN)/Chainsaw Man` | `chainsaw-man` | `chainsaw-man` | `en-web` |
| `Tachidesk/mangas/Mangakakalot (EN)/Dandadan` | `dandadan` | `dandadan` | `en-web` |
| `Tachidesk/mangas/Mangakakalot (EN)/Sousou No Frieren` | `frieren` | `frieren` | `en-web` |
| `Tachidesk/mangas/Mangakakalot (EN)/Spy X Family` | `spy-x-family` | `spy-x-family` | `en-web` |
| `Volumes/Sousou no Frieren`, `Volumes/Spy × Family`, `Volumes/Grand Blue Dreaming`, `Volumes/Maoujou de Oyasumi`, `Volumes/Ore dake Level Up na Ken` (five rows) | `frieren`, `spy-x-family`, `grand-blue`, `maoujou`, `ore-dake` | as the series | `en` |

`read_name` takes the chapter number from the first chapter marker (`Chapter N`, `Ch.N`, or a `c` token as PR 1's `chapter_at` reads it), never from bare digits. A `c` or `ch` token with a second number after `-` is a range. The volume hint comes from the first `Vol.N`, `Volume N` or `v` token. `extra` is true for a fractional number, or for `extra` joined to the number by `_` or a space (`c065_extra`); no other word marks an extra.

- [ ] **Step 1: Write the failing tests in `chapter_test/tests.rs`**

```rust
#[test]
fn names_read_as_section_1_says() {
    // (file name, number, extra, range, volume_hint), each asserted with the name in the message:
    // "VIZ Media_Chapter 8_ Chapter 8 - Volume 2 (1r0n).cbz"               8,     false, None,          Some(2)
    // "_a_nonymous_Vol.18 Ch.170.5 - Volume 18 Afterword.cbz"              170.5, true,  None,          Some(18)
    // "_a_nonymous_Ch.193 - Kanna and Mensealer Saikawa (Second Half).cbz" 193,   false, None,          None
    // "MangaPlus_Chapter 10_ Put It to Use.cbz"                            10,    false, None,          None
    // "www.mangakakalot.gg_Chapter 0.1.cbz"                                0.1,   true,  None,          None
    // "www.mangakakalot.gg_Chapter 246_ The Oni Club and How To Use It.cbz" 246,  false, None,          None
    // "Chapter 118.cbz"                                                    118,   false, None,          None
    // "Unknown_Chapter 0_ Oneshot.cbz"                                     0,     false, None,          None
    // "Grand Blue Dreaming - c065_extra (2020).cbz"                        65,    true,  None,          None
    // "Grand Blue Dreaming - c089 (2023).cbz"                              89,    false, None,          None
    // "Kaguya-sama wo Kataritai - v08 c194.5.cbz"                          194.5, true,  None,          Some(8)
    // "Spy × Family - c098.1 (2025).cbz"                                   98.1,  true,  None,          None
    // "Kobayashi-san Chi no Meidoragon - v16 c152.5.cbz"                   152.5, true,  None,          Some(16)
    // "One Piece - Cover Stories - Digital Colored Comics - c035-075 - Buggy's Crew Adventure Chronicles.cbz"
    //                                                                      None,  false, Some((35, 75)), None
    // "ch01-15"                                                            None,  false, Some((1, 15)),  None
    // "www.mangakakalot.gg_(1r0n).cbz" and "(1r0n) f.cbz"                  None,  false, None,          None
}

#[test]
fn the_number_check_keeps_extras_ranges_and_numberless_apart() {
    // same_number is true for "c001" with "Chapter 1", "c098.1" with "Chapter 98.1", and
    // "K Manga_Chapter 96.cbz" with "UToon_Chapter 96.cbz". It is false for "c089" with "c089_extra",
    // a range with the chapter of its first number, "(1r0n) f.cbz" with itself, and "c096" with "c097".
    // Each is asserted both ways round.
}

#[test]
fn the_held_out_chapters_are_the_designs() {
    // Kind::Chapter members of manifest() per HELD_OUT series: chainsaw-man 57, dandadan 168,
    // ruridragon 156, tongari 25, frieren 186, spy-x-family 162, grand-blue 20, maoujou 56,
    // ore-dake 200, kobayashi-iruru 18, kaguya-kataritai 206; 1,254 in all, every one Split::HeldOut.
    // The dev Tachidesk folder holds 58, every one Split::Dev.
}

#[test]
fn every_tachidesk_member_has_one_key() {
    // Every member whose path starts "Tachidesk/" has edition "en-web", and no other member has it.
}

#[test]
fn pr1_and_o340_members_keep_their_fields() {
    // Each manifest() member from PR 1's manifest.json equals PR 1's member in every field but split.
    // Split is HeldOut exactly for series "chainsaw-man" and "dandadan"; no member is Issue or Collected.
    // O340's tongari and ruridragon volumes are HeldOut, and its other volumes Dev.
}

#[test]
fn names_tsv_is_the_committed_list() {
    // names_tsv over manifest() equals include_str!("names.tsv"), each with its stamp line dropped.
}
```

- [ ] **Step 2: Run the standing tests and verify they fail**

Expected: FAIL to compile, as `chapter_test` does not exist.

- [ ] **Step 3: Implement `name.rs` and `members.rs`, and the gated tests `draft_chapter_test_members` and `chapter_test_names` in `chapter_test.rs`**

`draft_chapter_test_members` writes the sorted draft, pretty-printed, to `chapter_test/members.json` and prints each directory's count. `chapter_test_names` writes `chapter_test/names.tsv` and prints how many lines are marked `differs` and how many members read no number. Create `members.json` holding `[]` and an empty `names.tsv`, so the crate compiles before the drafts fill them.

- [ ] **Step 4: Draft the members and the names**

Run the gated tests `draft_chapter_test_members`, then `chapter_test_names`.
Expected: exit 0. Each chapter or volume folder's count equals its `$EV/copy/counts.txt` figure less any `cover.jpg` or `cover.png`, and the eight Tachidesk title folders sum to 636: its 645 less the 9 files in `thumbnails/`. `names.tsv` holds one line per member of `manifest()`.

- [ ] **Step 5: Run the standing tests and verify they pass**

Expected: PASS, with `volume_test`'s tests among them unchanged.

- [ ] **Step 6: Watch the pins catch their defects**

Apply each by hand, run the standing tests, see the named test fail, and restore:
- take the number from the first run of digits in the name (`names_read_as_section_1_says`, on `(1r0n)` and `(2020)`);
- read the volume marker before the chapter marker (the same test, on the VIZ name);
- drop the `extra` comparison from `same_number` (`the_number_check_keeps_extras_ranges_and_numberless_apart`);
- give one Tachidesk row its source's name as edition (`every_tachidesk_member_has_one_key`);
- leave PR 1's Chainsaw Man volumes in dev (`pr1_and_o340_members_keep_their_fields`).

- [ ] **Step 7: Commit**

Message: "The chapters test's members, and every name read as §1 reads it (PR 5a)".

---

### Task 3: Truth from the contents pages, part 1

**Files:**
- Create: `chapter_test/truth.rs` (`SHEET_VOLUMES: &[&str]`, paths relative to `$LIB`)
- Modify: `chapter_test.rs` (gated `chapter_truth_sheet`, which extracts when `$EV/truth/transcription.json` is absent and renders when it is present)
- Evidence: `$EV/truth/` (`<slug>/pNN.jpg`, `index.tsv`, `transcription.json`)

**Interfaces:**
- Consumes: `sheet::{truth_extract, truth_render}`, widened to `pub(in crate::match_experiment)` if needed
- Produces: `$EV/truth/transcription.json`, in the shape `manifest::apply_truth` reads (`volumes: [{path, pages, first, last, note}]`)

- [ ] **Step 1: List the sheet's volumes**

For each held-out series with a volume held, list its English volumes from the last held one back, until one whose range will reach the lowest whole chapter number in the series' folders. List a raw volume only where no English volume of that number is held: RuriDragon's `[眞藤雅興] ルリドラゴン 第05巻.cbz` and Tongari's `Tongari Boushi no Atelier v16`. Where the lowest whole number is 0 or 1 (Dandadan, RuriDragon, Frieren, Ore dake Level Up na Ken), that is every English volume. Elsewhere, start with the last three and extend in Step 4. Write the list into `SHEET_VOLUMES`.

- [ ] **Step 2: Extract**

Run the gated test `chapter_truth_sheet`, 12 pages a volume.
Expected: exit 0, and `$EV/truth/index.tsv` names every volume in `SHEET_VOLUMES`, none with an error.

- [ ] **Step 3: Transcribe Chainsaw Man, Dandadan, RuriDragon, Tongari and Frieren**

Read each volume's JPEGs, up to 8 images a script. In `transcription.json` record the contents page's `pNN` and the first and last chapter numbers, reading each number off the image and never from a file name. A volume with no contents page in its first 12 pages gets `pages: []` and a note. An unnumbered final chapter counts as N+1, as the owner approved for PR 1 (`docs/notes.md:27791-27792`).

- [ ] **Step 4: Extend where a range falls short**

Where a series listed by Step 1's last-three rule has a lowest whole number below its earliest transcribed range, add the volume before that range to `SHEET_VOLUMES`, extract and transcribe it, and repeat.

- [ ] **Step 5: Commit**

Commit `truth.rs` and `chapter_test.rs`: "The chapters test's truth sheet volumes (PR 5a)".

---

### Task 4: Truth, part 2; the owner's sheet; the truth applied

**Files:**
- Modify: `chapter_test/members.rs` (`name_truth`, `in_no_held_volume`), `chapter_test/members.json`, `chapter_test/truth.rs`, `chapter_test.rs` (gated `apply_chapter_truth`), `chapter_test/tests.rs`; `chapter_test/name.rs` and `names.tsv` only on the owner's word

**Interfaces:**
- Consumes: `manifest::apply_truth`, `truth.rs`, `$EV/truth/transcription.json`
- Produces, in `members.rs`:
  - `name_truth(m: &mut Manifest) -> Result<(), String>`. For each chapter in `committed()` whose reading has a volume hint V and which has no truth yet: `in_volume = V` with `truth = "name"` where V is held in its series or lies below L, the last volume held; `after_volume = L` where V is above L; nothing in a series with no volume held. It refuses a hint that a transcribed range contradicts, naming both.
  - `in_no_held_volume(m: &Manifest, i: usize) -> bool`: `after_volume` is set, or `in_volume` is a number no member of the series holds, or the series holds no volume

- [ ] **Step 1: Transcribe Spy × Family, Grand Blue Dreaming, Maoujou de Oyasumi and Ore dake Level Up na Ken**, as in Task 3 Steps 3 and 4.

- [ ] **Step 2: Write the failing tests**

```rust
#[test]
fn name_truth_by_example() {
    // A synthetic series holding v01–v03 and v05: "Vol.2 Ch.9" gives in_volume 2 with truth "name";
    // "Vol.4 Ch.20" gives in_volume 4, and in_no_held_volume; "Vol.7 Ch.40" gives after_volume 5.
    // In a series with no volume held, "Vol.1 Ch.1" sets nothing and is in_no_held_volume.
    // A hint whose number a transcribed range puts in another volume gives an Err naming both.
}

#[test]
fn the_chapter_members_are_consistent() {
    // Over manifest(): paths are unique; no member has both in_volume and after_volume; every member with
    // either has a truth; no fractional or zero chapter has either; every member's directory is a ROWS,
    // manifest::TABLE or O340 row. It prints, per held-out series, how many chapters lie inside a held
    // volume, in no held volume, or unlabelled: the figures Task 9's pre-registration quotes.
}
```

- [ ] **Step 3: Run them and verify they fail**, then implement `name_truth`, `in_no_held_volume` and the gated `apply_chapter_truth`. That test applies `transcription.json` through `manifest::apply_truth`, then `name_truth`, and writes `members.json`.

- [ ] **Step 4: Render the sheet**

Run `chapter_truth_sheet` again.
Expected: `$EV/truth/sheet.html`, with each volume's contents page beside its transcribed range. List in `transcription.json`'s notes every name whose hint disagrees with a range.

- [ ] **Step 5: OWNER STEP. The truth sheet and the marked names**

Stop with `NEEDS_OWNER`, giving `$EV/truth/sheet.html` and `$WT/crates/taiyaku-cli/src/match_experiment/chapter_test/names.tsv`, with the number of `differs` lines and of names read with no number. The owner confirms or corrects each range and each disagreeing hint, reads the marked names, and may add extra-mark words. Record every correction, dated, in `transcription.json`. A parser change goes into `name.rs` with a new case in `names_read_as_section_1_says`, and `chapter_test_names` runs again.

- [ ] **Step 6: Apply, and run the standing tests**

Run `apply_chapter_truth`, then the standing tests.
Expected: exit 0, then PASS.

- [ ] **Step 7: Watch the pins catch their defects**

Set `in_volume` instead of `after_volume` for a hint past the last held volume (`name_truth_by_example`). Let a fractional chapter keep an `in_volume` from its name (`the_chapter_members_are_consistent`).

- [ ] **Step 8: Commit**

Commit `members.json`, `members.rs`, `truth.rs`, `chapter_test.rs`, the tests, and any `name.rs` and `names.tsv` change the owner approved: "Truth for the chapters test: names, and contents pages the owner confirmed (PR 5a)".

---

### Task 5: The pairs, the copy classes and the control

**Files:**
- Create: `chapter_test/pairs.rs`, `chapter_test/control.rs`, `chapter_test/control_pairs.json`
- Modify: `chapter_test/tests.rs`; `chapter_test.rs` (gated `chapter_control`); `volume_test.rs`, `volume_test/control.rs` and `volume_test/bar.rs` (widen `mod control`, `mod bar`, `fresh_prints`, `differs`, `find`, `read_pr1` and `Pr1Row`, and nothing else)

**Interfaces:**
- Consumes: `name::{read_name, same_number}`, `members::{manifest, in_no_held_volume, HELD_OUT}`, `manifest::split_of`, the `volume_test` items above
- Produces, in `pairs.rs`:
  - `enum Family { OwnVolumes, EveryVolume, SameNumber, SameSeries }`
  - `pairs(m: &Manifest, leaders: &[Vec<usize>], split: Split) -> Vec<((usize, usize), BTreeSet<Family>)>`: each unordered pair once, as `(i, j)` with `i < j`, of the given split only. `OwnVolumes`: each `Chapter`, `ChapterPack` or `Extra` member against every `Volume`, `Pack` or `Omnibus` member of its series, and against its `leaders`. `EveryVolume`: each chapter that is `in_no_held_volume`, against every volume-like member. `SameNumber`: two chapters that `same_number` reads alike, of any series. `SameSeries`: any two chapters of one series.
  - `enum CopyClass { Copy, Unlabelled, Wrong, DifferentNumber }` and `copy_class(m: &Manifest, a: usize, b: usize) -> CopyClass`: `DifferentNumber` unless `same_number`; then `Wrong` for two series, `Unlabelled` for a fractional or zero number, `Copy` otherwise
- Produces, in `control.rs`: `control_pairs() -> Vec<(String, String)>` from `include_str!("control_pairs.json")`; and `run(library: &Path, ev: &Path, pr1: &Path, log: &mut Log) -> Result<(), String>`, which fingerprints the pairs into a new `$EV/control/fp-cache-<unix seconds>`, refuses a cache hit, compares slots, long-paired slots, runs and verdict with each pair's row in `$PR1/dev/scores.tsv`, and ends with `control: 10 of 10 pairs reproduced`

`control_pairs.json` holds ten pairs from `$PR1/dev/scores.tsv`, with paths in full. Two are named: Kaguya's fan `v20 c201.5` against `v22 c221.5`, the chapter rule's highest dev negative; and Kobayashi's fan `v4 c32` against raw v05, the exploratory line's. The other eight are the first row, in path order, of each of these: a `ChapterIn` chapter against an English volume; a `ChapterIn` chapter against a raw volume; a `ChapterNotIn` chapter against a neighbouring volume; an `after_volume` chapter against its series' last volume; an `OtherSeries` chapter against a volume; a `CoverStories` range against a One Piece volume; two chapters of one series; a chapter under 8 slots against a volume. No member of a held-out series may appear.

- [ ] **Step 1: Write the failing tests**

```rust
#[test]
fn pair_families_by_example() {
    // Synthetic: series A holds en v01–v03 and raw v01–v02; A's c5 is in v01 and A's c30 after v03;
    // series B holds en v01, and B has a c5. A's c5 has OwnVolumes pairs with all five A volumes and none
    // with B's v01 unless it is a leader. A's c30 has EveryVolume pairs with all six volumes. A's c5 and
    // B's c5 are SameNumber; A's c5 and c30 are SameSeries. Every pair appears once, with i < j.
    // A dev call holds no pair with a held-out member.
}

#[test]
fn copy_classes_by_example() {
    // Copy: "K Manga_Chapter 96.cbz" and "UToon_Chapter 96.cbz", both tongari.
    // Unlabelled: Chapters/Spy × Family c112.1 and Tachidesk Spy X Family "Chapter 112.1"; ruridragon 0 with 0.
    // Wrong: dandadan "Chapter 100" and spy-x-family "Chapter 100".
    // DifferentNumber: grand-blue c089 and c089_extra; dandadan "(1r0n)" and "Chapter 5"; a range and any chapter.
    // Each is asserted both ways round.
}

#[test]
fn fractional_copies_stay_unlabelled() {
    // Over manifest(): every pair copy_class calls Copy reads a whole number of 1 or more, and every
    // same-series pair of one fractional or zero number is Unlabelled.
}

#[test]
fn copies_by_name_match_the_design() {
    // Over manifest(): held-out Copy 198 (ruridragon 136, tongari 11, frieren 36, spy-x-family 15) and
    // Unlabelled 11; dev Copy 21 and Unlabelled 1, all Kobayashi.
}

#[test]
fn control_pairs_are_ten_distinct_dev_pairs() {
    // Ten pairs, none twice either way round, and no member of a HELD_OUT series.
}
```

- [ ] **Step 2: Run them and verify they fail**, then implement `pairs.rs`, `control.rs` and `control_pairs.json`, and run the standing tests to a PASS.

- [ ] **Step 3: Run the control**

Run the gated test `chapter_control`.
Expected: exit 0 and `control: 10 of 10 pairs reproduced`. **If any pair differs, stop.** Report the pair and both values: the bars cannot be compared with PR 1's scores from this code, and what happens next is the owner's decision.

- [ ] **Step 4: Watch the pins catch their defects**

Call one fractional number a `Copy` (`fractional_copies_stay_unlabelled`, `copies_by_name_match_the_design`). Drop the `SameSeries` family (`pair_families_by_example`). Let a range pass `same_number` (`copy_classes_by_example`). Put a Chainsaw Man volume into `control_pairs.json` (`control_pairs_are_ten_distinct_dev_pairs`).

- [ ] **Step 5: Commit**

Message: "The chapters test's pairs, copy classes and control (PR 5a)".

---

### Task 6: Approach B's placement (line 6)

**Files:**
- Create: `chapter_test/place.rs`
- Modify: `chapter_test/tests.rs`

**Interfaces:**
- Produces, in `place.rs`:
  - `Chapter { number: Option<f64>, extra: bool, range: Option<(f64, f64)>, slots: u32, hint: Option<u32>, scores: BTreeMap<u32, f64>, copy_anchor: Option<u32> }`. `scores` holds C against each held volume number, the best over that volume's editions, and is empty under 8 slots. `copy_anchor` is the volume a copy in another folder anchored in.
  - `enum Placed { Anchor(u32), Copy(u32), Number(u32), Between(u32), ItemAfter(u32), ItemBefore(u32), Entry, EntryEnd }`
  - `anchor(c: &Chapter, bar: f64) -> Option<u32>`: §4 step 1. No anchor under 8 slots, and none where two volume numbers share the top score.
  - `place(folder: &[Chapter], held: &BTreeSet<u32>, bar: f64) -> Vec<Placed>`: §4 steps 1 to 6 for one folder, in the folder's order

`place` follows §4 as written. Anchors come first, then step 2 from `copy_anchor`. Steps 3 and 4 place by number a chapter that is neither an extra nor a range, comparing numbers within the folder only. Step 4 joins the higher score, then the hint, and the earlier volume only when neither volume scored. Step 5 sends an unanchored extra or range to `ItemAfter` the volume of the folder's nearest placed whole chapter below it; to `ItemBefore` the volume of its nearest above when none is below; or to `Entry` past the last volume. It sends a numberless chapter to `EntryEnd`. Everything else is `Entry`.

- [ ] **Step 1: Write the failing tests**, one per step, each on a folder where right and wrong differ

```rust
#[test] fn an_anchor_takes_the_highest_c_volume()        // c072: 0.68 against v09, 0.91 against v10, bar 0.61 → Anchor(10)
#[test] fn a_tie_between_two_volumes_anchors_nowhere()    // 0.9 against both v09 and v10 → no anchor
#[test] fn a_copy_follows_its_partners_anchor()           // nothing at the bar, copy_anchor Some(4) → Copy(4)
#[test] fn a_chapter_between_two_anchors_of_one_volume_joins_it()   // anchors 40 and 44 in v06 → 42 is Number(6)
#[test] fn a_chapter_below_volume_ones_first_anchor_joins_volume_one() // first anchor 3 in v01 → 1 is Number(1);
                                                          // first anchor in v02 → Entry
#[test] fn a_chapter_between_adjacent_volumes_joins_the_higher_score() // anchors 8 in v01 and 10 in v02: 9 scoring
                                                          // 0.3 and 0.5 → Between(2); equal scores with hint 1 → Between(1);
                                                          // under 8 slots with no hint → Between(1)
#[test] fn no_number_placement_across_a_missing_volume()   // held {3, 5}, anchors 20 in v03 and 30 in v05 → 25 is Entry
#[test] fn extras_ranges_and_numberless_go_by_pages_only() // unanchored 42.5 between anchors in v06 → ItemAfter(6), never
                                                          // Number; a range likewise; a numberless chapter → EntryEnd
#[test] fn a_chapter_above_the_last_anchor_goes_to_the_entry()
#[test] fn numbers_compare_within_one_folder()             // another folder's anchors place none of this folder's chapters
#[test] fn a_short_chapter_goes_by_number_only()           // 5 slots never anchors; between anchors in v03 → Number(3)
```

- [ ] **Step 2: Run them and verify they fail**, then implement `place.rs` and run the standing tests to a PASS.

- [ ] **Step 3: Watch the pins catch their defects**

Treat v03 and v05 as adjacent (`no_number_placement_across_a_missing_volume`). Let an extra fill by number (`extras_ranges_and_numberless_go_by_pages_only`). Join the earlier volume on a tie without reading the hint (`a_chapter_between_adjacent_volumes_joins_the_higher_score`). Compare numbers across folders (`numbers_compare_within_one_folder`). Let a short chapter anchor (`a_short_chapter_goes_by_number_only`). Take the first volume over the bar rather than the highest (`an_anchor_takes_the_highest_c_volume`).

- [ ] **Step 4: Commit**

Message: "Approach B's placement for the chapters test (PR 5a)".

---

### Task 7: Scoring and the bars

**Files:**
- Create: `chapter_test/run.rs`, `chapter_test/bars.rs`, `chapter_test/verdicts.json` (`[]`)
- Modify: `chapter_test.rs` (gated `score_chapter_dev`, `freeze_chapter_bars`, `the_frozen_bars_are_their_own_arithmetic`), `chapter_test/tests.rs`

**Interfaces:**
- Consumes: `lookup::{print_all, lookup_all, LEADERS}`, `features::{aligned, oriented}`, `manifest::{label, Adjudication}`, `rule::{dev_outcome, GAP, MIN_CHAPTER_SLOTS}`, `pairs::*`, `members::manifest`, `control::run`
- Produces, in `run.rs`:
  - `PairRow { a: String, b: String, split: Split, families: String, label: String, copy: String, a_slots: u32, b_slots: u32, long_paired: u32, c: f64, v: f64, runs: usize, verdict: String }`, with A the side with fewer slots
  - `LookupLine { member: String, ranked: Vec<String> }`: a chapter's top `LEADERS` volume-like members by votes, or a volume's chapter members in vote order
  - `score(library: &Path, ev: &Path, m: &Manifest, split: Split, log: &mut Log) -> Result<(Vec<PairRow>, Vec<LookupLine>), String>`. It prints into `$EV/fp-cache` every dev member, and the held-out ones only when `split` is held out; takes the leaders from `lookup_all`; takes the pairs from `pairs::pairs`; and aligns them in parallel with rayon, since 5a makes no timing claim. It writes `$EV/<split>/lookup.tsv`.
  - `scores_text(stamp: &str, rows: &[PairRow]) -> String` and `read_scores(text: &str) -> Result<(String, Vec<PairRow>), String>`: a TSV whose C and V cells are recomputed from the integer cells on reading, as `volume_test::bar::Pr1Row::v` does
- Produces, in `bars.rs`:
  - `LINK_NUMBERS: u32 = 2`, `WRONG_PLACEMENTS: u32 = 0`
  - `Frozen { stamp: String, chapter_in_volume: Option<f64>, chapter_in_volume_pair: Option<(String, String, f64)>, copy: Option<f64>, copy_pair: Option<(String, String, f64)>, gap: f64, link_numbers: u32, wrong_placements: u32, members_sha256: String, pairs_sha256: String, names_sha256: String, dev_scores_sha256: String, dev_verdicts_sha256: String }` (serde)
  - `derive(m: &Manifest, dev: &[PairRow], verdicts: &[Adjudication]) -> Result<Frozen, String>`. It reads only the verdicts on dev pairs. The chapter-in-volume bar is `dev_outcome` over dev rows whose A is a chapter, range or numberless chapter of 8 slots or more and whose B is volume-like, the negatives being `ChapterNotIn`, `OtherSeries` and `CoverStories` after verdicts. The copy bar is `dev_outcome` over dev rows of two chapters of 8 slots or more that pass `same_number`, the negatives being `Wrong` and `Unlabelled` judged different. It refuses an unlabelled dev pair at or above a bar that has no verdict.
  - `read_frozen(text: &str) -> Result<Frozen, String>`

`score_chapter_dev` refuses an existing `$EV/fp-cache`, runs `control::run` first, scores dev into `$EV/dev/scores.tsv`, and logs `held-out members printed: 0`. `freeze_chapter_bars` writes `chapter_test/bars.json` from `$EV/dev/scores.tsv` and `verdicts.json`. `the_frozen_bars_are_their_own_arithmetic` derives again, compares with `bars.json`, and prints `frozen: ` with each bar.

- [ ] **Step 1: Write the failing tests**

```rust
#[test] fn the_chapter_in_volume_bar_is_the_highest_dev_negative_plus_the_gap()
    // Rows: ChapterNotIn 0.46, OtherSeries 0.30, two chapters against each other 0.87, a 5-slot chapter at 0.95,
    // ChapterIn 0.99 → bar 0.61, from the 0.46 pair. Add a negative at 0.86 → no bar (above 1).
#[test] fn the_copy_bar_reads_only_pairs_that_pass_the_number_check()
    // Wrong 0.20, which passes same_number; DifferentNumber 0.95 → bar 0.35, from the Wrong pair
#[test] fn an_unjudged_unlabelled_dev_pair_at_the_bar_is_refused()
#[test] fn held_out_verdicts_do_not_move_the_bars()
#[test] fn scores_round_trip_and_recompute_c_and_v()
#[test] fn the_dev_run_refuses_a_used_cache()
```

- [ ] **Step 2: Run them and verify they fail**, then implement, and run the standing tests to a PASS.

- [ ] **Step 3: Watch the pins catch their defects**

Count rows of two chapters in the chapter-in-volume bar (`the_chapter_in_volume_bar_is_the_highest_dev_negative_plus_the_gap`). Drop the slot gate (the same test). Derive the copy bar from every pair of chapters (`the_copy_bar_reads_only_pairs_that_pass_the_number_check`). Let `derive` read every verdict (`held_out_verdicts_do_not_move_the_bars`).

- [ ] **Step 4: Commit**

Message: "Scoring and bars for the chapters test (PR 5a)".

---

### Task 8: Judgement, the held-out run and the owner's sheets

**Files:**
- Create: `chapter_test/judge.rs`
- Modify: `chapter_test/run.rs` (preflight, the held-out run, rejudging, sheets); `chapter_test.rs` (gated `chapter_dev_report`, `chapter_dev_sheets`, `score_chapter_held_out`, `chapter_held_out_sheets`, `rejudge_chapter_held_out`); `chapter_test/tests.rs`; `volume_test.rs` and `volume_test/run.rs` (widen `mod run`, `git_facts`, `GitFacts`, `all_committed` and `no_code_since_the_freeze`, and nothing else)

**Interfaces:**
- Consumes: `place::*`, `bars::{Frozen, derive, read_frozen}`, `run::{PairRow, LookupLine, score, read_scores}`, `sheet::{pairing_sheet, SheetPair, Question}`, `held_out::one_commit`, the `volume_test::run` items above
- Produces, in `judge.rs`:
  - `enum Outcome { Passes, PassesAfter(u32), Fails, Untested }`
  - `Judged { outcome: Outcome, failures: Vec<(String, String)>, to_owner: Vec<(String, String)>, relabels: u32 }`
  - `chapter_in_volume(m: &Manifest, rows: &[PairRow], bar: Option<f64>, verdicts: &[Adjudication]) -> Judged`, for lines 1 and 2
  - `copy_rule(m: &Manifest, rows: &[PairRow], bar: Option<f64>, verdicts: &[Adjudication]) -> (Judged, Vec<(String, String)>)`, the second part being the folder links `LINK_NUMBERS` forms
  - `approach_b(m: &Manifest, rows: &[PairRow], frozen: &Frozen, verdicts: &[Adjudication]) -> (Judged, Vec<VolumeLine>)`, where `VolumeLine` holds a held volume, a folder, the numbers of its last anchor and last chapter, the chapters placed by number, how many landed right, and step 4's chapters
  - `to_judge(m: &Manifest, rows: &[PairRow], frozen: &Frozen, verdicts: &[Adjudication]) -> Vec<SheetPair>`: the pairs awaiting the owner, unlabelled ones at or above a bar and labelled negatives at or above `rule::SHOWN_NEGATIVE`, at most `score::ROUND` a round
  - `report_text(stamp: &str, m: &Manifest, dev: &[PairRow], held_out: &[PairRow], lookups: &[LookupLine], frozen: &Frozen, verdicts: &[Adjudication]) -> String`: lines 1 to 7 in order, as the design lists each, dev and held out side by side; `chainsaw-man`, `dandadan`, `tongari` and `ruridragon` on lines of their own; and, last, one `verdict:` line per rule
- Produces, in `run.rs`: `preflight(...) -> Result<(), String>`. It refuses an uncommitted change; a `bars.json` that `derive` over `$EV/dev/scores.tsv` and the dev verdicts does not give; more than one commit touching `bars.json`; a commit since the freeze touching `crates/`, `Cargo.toml` or `Cargo.lock`, unless it holds `chapter_test/verdicts.json` alone; a cache entry for any held-out member, found through the cache's own lookup; and a `report.txt` already in `$EV/held-out`.

The judgement follows the design's "Each line's bar and pass rule". A verdict on a pair below the bar, on a labelled positive, or on a path that is not a member is an `Err`. `chapter_dev_report` writes `$EV/dev/report.txt` from the dev scores with the bars `derive` gives. `chapter_dev_sheets` and `chapter_held_out_sheets` write the next round's `to-judge-N.json` and sheets, or print `no pair awaits the owner`. `score_chapter_held_out` runs `preflight`, scores held out, logs `held-out cache hits: 0`, and writes `$EV/held-out/scores.tsv`, `report-first.txt` and `report.txt`. `rejudge_chapter_held_out` rewrites `report.txt` alone.

- [ ] **Step 1: Write the failing tests**

```rust
#[test] fn a_tie_with_a_wrong_volume_fails()                 // 0.9 against its own v05 and a wrong v06 → Fails;
                                                             // 0.9 against en v05 and raw v05 → Passes
#[test] fn a_wrong_pair_the_right_volume_outscores_is_reported_not_failed()
#[test] fn a_line_two_pair_exactly_at_the_bar_fails()
#[test] fn untested_when_held_out_has_no_negative()
#[test] fn a_link_between_two_series_fails_the_copy_rule()   // copies of two numbers at the bar across dandadan and spy-x-family
#[test] fn copies_of_one_number_form_no_link()               // one number across two folders of one series → no link
#[test] fn one_misplacement_fails_line_six()
#[test] fn a_relabel_reads_passes_after()                    // "same" on a labelled negative at the bar → PassesAfter(1)
#[test] fn a_verdict_below_the_bar_or_on_a_positive_is_refused()
#[test] fn the_held_out_run_refuses_a_cached_held_out_member()
#[test] fn the_held_out_run_refuses_a_code_commit_since_the_freeze() // and allows one holding verdicts.json alone
```

- [ ] **Step 2: Run them and verify they fail**, then implement, and run the standing tests to a PASS.

- [ ] **Step 3: Watch the pins catch their defects**

Let a tie with a wrong volume pass (`a_tie_with_a_wrong_volume_fails`). Compare with `>` instead of `>=` (`a_line_two_pair_exactly_at_the_bar_fails`). Link folders on one number (`copies_of_one_number_form_no_link`). Skip the cache check (`the_held_out_run_refuses_a_cached_held_out_member`). Allow any commit since the freeze (`the_held_out_run_refuses_a_code_commit_since_the_freeze`).

- [ ] **Step 4: Commit**

Message: "Judgement and the held-out run for the chapters test (PR 5a)".

---

### Task 9: The dev run, the owner's dev rounds and the freeze

**Files:**
- Create: `chapter_test/bars.json`, written only by `freeze_chapter_bars`
- Modify: `chapter_test/verdicts.json` (the owner's words only); `docs/notes.md` (a new section after "Edition matching by content: the volume-against-volume test (2026-11-18)"); `docs/status.md` (the two test counts)

**Interfaces:**
- Consumes: `score_chapter_dev`, `chapter_dev_sheets`, `chapter_dev_report`, `freeze_chapter_bars`, `the_frozen_bars_are_their_own_arithmetic`
- Produces: the freeze commit, which Task 10's preflight checks

- [ ] **Step 1: Confirm no member has a print yet**

Run `ls -A $EV/fp-cache 2>&1`. Expected: no such directory. If it exists, stop and tell the owner.

- [ ] **Step 2: Run the dev measurement**

Run the gated test `score_chapter_dev`, with a timeout of several hours.
Expected: exit 0. The log shows `control: 10 of 10 pairs reproduced`, then `held-out members printed: 0`, and `$EV/dev/scores.tsv` exists. If the run stops partway, report it; a rerun needs `$EV/fp-cache` removed first, in a call of its own with the literal path, and the pre-registration discloses the rerun.

- [ ] **Step 3: OWNER STEP. Dev rounds, while any pair awaits a verdict**

Run `chapter_dev_sheets`. If it prints `no pair awaits the owner`, go on. Otherwise stop with `NEEDS_OWNER` and the round's sheet path. Record each answer in `verdicts.json` as an `Adjudication` with `by: "owner"`, the date and the owner's words; commit `verdicts.json` alone; and run `chapter_dev_sheets` again.

- [ ] **Step 4: Write the dev report**

Run `chapter_dev_report`. Expected: exit 0, and `$EV/dev/report.txt` ends with one `verdict:` line per rule.

- [ ] **Step 5: Write the pre-registration into `docs/notes.md`**

Add `## Content matching PR 5a: the chapters test (<date>)` and under it `### Pre-registered before this measurement fingerprinted any held-out file`. Cover, in order: what is measured and why; the material, the held-out table and the dev additions; the disclosures (Chainsaw Man's and Dandadan's volumes as PR 1 dev members, Tongari's and RuriDragon's as O340's, and the truth sheet's first 12 pages of held-out volumes decoded to transcribe); the truth and its counts from `the_chapter_members_are_consistent`; the pair families; each line's bar method and pass rule; the control; dev's result per line from `$EV/dev/report.txt`; what each outcome decides, in the design's words; and what will not be adjusted once the held-out run begins.

- [ ] **Step 6: Freeze the bars**

Run the gated test `freeze_chapter_bars`.
Expected: exit 0. `bars.json` names the pair behind each bar, or holds `null` where none fits. **Report the values to the controller, and do not edit the file.**

- [ ] **Step 7: Run the gate**

Update both test counts in `docs/status.md`, then run the gate. Expected: as under Global Constraints.

- [ ] **Step 8: Commit the freeze and record its time**

Add `bars.json`, `docs/notes.md` and `docs/status.md` in one commit: "Freeze the chapters test's bars before any held-out file is read (PR 5a)". Then run `git -C $WT log -1 --format='%h %aI %at %cI' >| $EV/logs/freeze-commit.txt`.

- [ ] **Step 9: Prove the freeze holds**

Run `git -C $WT log --format=%H -- crates/taiyaku-cli/src/match_experiment/chapter_test/bars.json`. Expected: exactly one line.

Run `git -C $WT diff --exit-code main...HEAD -- crates/taiyaku-cli/src/match_experiment/bars.json crates/taiyaku-cli/src/match_experiment/manifest.json crates/taiyaku-cli/src/match_experiment/volume_test/bar.json crates/taiyaku-cli/src/match_experiment/volume_test/members.json`. Expected: exit 0, with no output.

Run the gated test `the_frozen_bars_are_their_own_arithmetic`. Expected: exit 0, and `frozen: ` followed by the values in `bars.json`.

---

### Task 10: The held-out run and the owner's rounds

**Files:**
- Modify: `chapter_test/verdicts.json` (the owner's words only)

**Interfaces:**
- Consumes: `score_chapter_held_out`, `chapter_held_out_sheets`, `rejudge_chapter_held_out` and the freeze commit

- [ ] **Step 1: OWNER STEP. The go-ahead**

Show the owner each bar and the pair that set it, the control's result, dev's result for each line, and the disclosures. Do not continue without their word.

- [ ] **Step 2: Record the library's state**

`stat` the three `library.db` files into `$EV/logs/library-before-run.txt`, then `touch $EV/logs/run-start`.

- [ ] **Step 3: Run the measurement**

Run the gated test `score_chapter_held_out`, with a timeout of several hours.
Expected: exit 0. The log shows the preflight passing and `held-out cache hits: 0`. `$EV/held-out/report.txt` and `report-first.txt` each end with one `verdict:` line per rule. If the preflight refuses, or a member cannot be read, tell the owner and change nothing.

- [ ] **Step 4: Prove the library was not written to**

`stat` the three files again and compare. Then run `find $LIB -newer $EV/logs/run-start >| $EV/logs/isolation-newer.txt 2>&1`, the same with `-cnewer` into `isolation-cnewer.txt`, and `wc -l` on both.
Expected: the stat unchanged, and 0 lines in both files.

- [ ] **Step 5: OWNER STEP. Every pair awaiting a verdict, at most 40 a round**

Run `chapter_held_out_sheets`. If it prints `no pair awaits the owner`, this task is done. Otherwise stop with `NEEDS_OWNER` and the round's sheet path. Record each ruling in `verdicts.json` (`by: "owner"`, the date, the owner's words), commit `verdicts.json` alone, run `rejudge_chapter_held_out`, and go on to the next round. `report-first.txt` stays as written, and every relabel appears in the result.

---

### Task 11: The result, the status rows and the claim check

**Files:**
- Modify: `docs/notes.md`, `docs/status.md`

- [ ] **Step 1: Write the result into `docs/notes.md`**

Under the pre-registered section add `### The result`, taking every figure from `report.txt`, `report-first.txt`, the logs or `$EV/copy/`. Cover:
- the copy and its isolation proof, and the control;
- the proof of order: the freeze's author time from `freeze-commit.txt` and the run log's first stamp, both in UTC and "on the branch before its squash merge", and held-out cache hits 0;
- the run's isolation proof;
- each rule's verdict, with the first report's beside the final one where the owner relabelled, and each failure with the owner's ruling;
- line 1's chapters anchored right, of its positives, by series, with the four disclosed series on lines of their own; line 2's false anchors; line 3's copies clearing the bar and the links formed; lines 4, 5 and 7 as reported; line 6 by volume;
- what the result decides, in the design's words.

- [ ] **Step 2: The rows in `docs/status.md`**

Open a row for each finding the result leaves for 5b to 5e, claiming its O-number now. Change O338's and O340's prose only where the result changes what they say, and leave both open. Then `rg -n` each O-number touched over `$WT/docs` and `$WT/web/src`, read every hit, and check that each row still has exactly six `|` characters.

- [ ] **Step 3: Run the gate and check every claim**

Run the gate. Expected: as under Global Constraints.

Trace each figure added to the notes, the rows and the PR body to its evidence file. Grep the branch's added lines for hex strings of 7 to 40 characters that main cannot reach.
Expected: every figure traces to a file, and no branch-only hash is cited.

- [ ] **Step 4: Commit**

Message: "The chapters test's result (PR 5a)".

- [ ] **Step 5: OWNER STEP. Hand the result over**

Report each rule's verdict, the relabels, line 6's placements and line 5's figures. The owner decides what 5b to 5e do with them.

---

## Self-review

- **Spec coverage.** The material and the copy: Tasks 1 and 2. Truth from names, contents pages and the owner's sheet: Tasks 3 and 4. Truth for copies: Task 5 (`copy_class`). Lines 1 and 2: Tasks 7 and 8 (`chapter_in_volume`). Line 3 and its link count: Tasks 5, 7 and 8. Line 4: Task 8's report. Line 5: Task 7's `LookupLine` and Task 8's report. Line 6 and its own bar: Tasks 6 and 8. Line 7: Task 2's `names.tsv` and Task 4's owner step. Bars frozen before held out, with the proof of order: Tasks 7, 9 and 10. The outcome: Global Constraints and Task 11. Notes and rows: Tasks 9 and 11. The pre-flight: Task 1.
- **Steps.** Each code step names its file, its signatures and the values the spec pins. Algorithms are cited to §4 and to the design rather than written out.
- **Types.** `Reading`, `same_number`, `Member`, `Manifest`, `PairRow`, `LookupLine`, `Frozen`, `CopyClass`, `Family`, `Placed` and `Outcome` keep the same names in every task that uses them.
- **Review Focus.** Each of the five has its test in the task that owns the code: Tasks 2, 5, 8, 6 and 8.
- **Proportion.** The plan holds tables, signatures and test cases, and no function body.
