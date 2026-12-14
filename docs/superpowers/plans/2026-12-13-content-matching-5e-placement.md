# Content matching PR 5e-1: placement by pages. Implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every derive puts a loose chapter into the volume its pages pair with at the chapter-in-volume bar; a chapter its pages do not place stays where 5c puts it; the match pass derives once a chapter lookup stores a pair at its bar; the scan report counts what was placed and what was left, and the volume panel says a chapter was placed by its pages (design §4 step 1, §4 "What a placement does"; O765's ruling; Davey's rulings of 2026-12-13). Directories following their placed chapters, copies of one chapter and ⇄ are 5e-2's (ruling 4).

**Architecture:** A new derive module, `derive::placement`, runs after `joins::apply` and before `Placed::of`. It reads the chapter pairs derive may use (`chapter_matches::readable`) and moves each anchored chapter out of its entry group into the group now holding its volume's file, under its own edition key, where the copy pick files it beside a whole copy of that volume. A chapter placed in a volume's work still takes part in the match pass as a chapter (decision 12). The match pass derives once a chapter lookup stores a `volume` pair at its bar. Readers' rows follow through 5d's `follow`, which this PR first makes build a source edition's page order once per derive. The volume panel reads a chapter card's label from its pair at serve time (ruling 7). No migration.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `taiyaku-cli`), SQLite through rusqlite, React/TypeScript (`web/`: the scan report's rows, the volume panel's label).

**Spec:** `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md` §4 (:433-521), §5 (:523-538), §6 (:540-614), §9 (:646-676), Delivery 5 (:765-769), "Checks that prove it" (:781-806), "Left to the builder" (:807-828), "Rulings and calls" (:286-334), "Conflicts with earlier rulings" (:882-951). Line numbers here are on `3149857c`. **Davey's rulings of 2026-12-13 govern over the design's text** (see "Owner rulings" below); Task 11 brings the design's text into line.

## Where this runs

- Worktree `/home/davey/projects/taiyaku/.claude/worktrees/content-matching-5e`, branch `content-matching-5e` on `origin/main` 3149857c. BASE is the merge-base the ledger records, moved by each rebase (`git rebase origin/main`, never a merge of main); never `--amend`; never push from a task.
- Ledger `/home/davey/projects/taiyaku/.claude/worktrees/content-matching-5e/.superpowers/sdd/2026-12-13-content-matching-5e-placement/progress.md`; briefs and reports beside it (a report's first line `STATUS: DONE` or `STATUS: BLOCKED: <why>`). EV is `/home/davey/.local/state/agents/taiyaku/content-matching-5e/evidence/`; BIG (stores, library copies, release builds) is `/home/davey/.local/state/agents/taiyaku/content-matching-5e/scratch/`. Nothing under `target/` is evidence.
- Cargo: `CARGO_TARGET_DIR=/home/davey/.local/state/agents/taiyaku/content-matching-5e/scratch/target`, `--test-threads=8` (`NEXTEST_TEST_THREADS=8`, `RUST_TEST_THREADS=8` for the gate). Clippy runs `--all-targets`. Heavy runs wait for a 1-minute load under 32 and no other taiyaku heavy job. The shell is zsh: noclobber (start a log with `>|`), `grep` is a function (use `rg`), `cd` is zoxide (use `git -C` and absolute paths). Long runs go into a log; read its summary lines; never pipe a gate through `tail`.
- Subagent-driven (ruling 9), `model: "opus"` on every Agent call, one implementer at a time. An implementer who finds an instruction here wrong reports it rather than repairing it.
- Call estimates in the task headings come from 5d's implementers' counts: its tasks ran 190 to 380 calls, most of it a fixed cost per task (its Task 7, four tests: 190 calls; Task 2, five tests: 215; Task 1, thirteen tests: 294), so about 150 calls for a task before its tests, and 12 to 25 for each test with its defect. AGENTS.md caps a task at ~350 calls (ruling 10). A task holds what a reviewer passes or fails together, in parts with a commit each; an implementer nearing ~350 calls reports at that point rather than finishing. A heading's "was" names the task's numbers in the 26-task cut this plan replaces; the tasks that left 5e-1 are in `/home/davey/.local/state/agents/taiyaku/content-matching-5e/planning/5e-2-carry.md`, outside the repository. Pre-flight findings name the 12-task cut's numbers.

## Owner rulings (Davey, 2026-12-13; do not re-open)

At ~08:10Z:

1. **O765: no chapter is placed by number.** §4 steps 3 and 4 do not ship, nor step 4's placement-time score or tie rule. A chapter its pages do not place goes where steps 5 and 6 send it: the chapter entry, or §6's place for an extra, range or numberless chapter. That includes a chapter under 8 slots, and a `vN cM` file whose pages do not confirm volume N in a library with matching on (Conflicts 2). **The scan report counts the chapters left in the chapter entry**, in `DeriveReport`, the serve JSON, the CLI line and the web scan report, as 5d counts waiting rows.
2. **O767: trim and crop misses are a known limit** (Frieren fan c029 against VIZ v04; RuriDragon's MangaPlus copies). No new print version; O767 stays open; the notes record the limit.
3. 5e goes before pack cuts B.

At ~09:20Z, on the 26-task cut's open questions and the pre-flight's owner findings (4, 5 and 13): "raise the call cap on this agents.md to 350, and yes take all your other recommendations". Numbered on from the first three:

4. **5e is three PRs.** 5e-1, placement by pages, is this plan. 5e-2: directories follow their placed chapters, copies of one chapter, and ⇄. 5e-3: §9's chapter lines, Split, Put in a volume and Undo (migration 045), §6's extras and ranges as items between volumes, and copies linking two series with no anchor. Manga/Chapters, Manga/Extras and the Tachidesk directory stay out of the NAS library until 5e-3 merges.
5. **O884 is deferred.** No task here builds it, and O884 stays open. The NAS's Bocchi files were renamed on 2026-12-13, and manga-test keeps the case. If it is built later, option C, the narrow fold, is the chosen approach (its task and the options are in the carry file).
6. **Report labels.** New: "Chapters placed in a volume by their pages". `chapters_in_entries`'s label becomes "Chapters left in their series' chapter entry" (was "Chapters in their series' chapter entry"). Both sit beside "Chapters joined to their volume by name".
7. **A chapter placed by its pages never reads "Found by its name", with no migration.** The volume panel reads the label of a `name` card that is a chapter (`spare.copy_chapter`, 040_chapter_entry.sql:13, which `copies::CopyCard.chapter` reads) from the chapter's readable `chapter_match` pair at serve time (decision 5, Task 10). The wording is UI copy, which the owner may change.
8. **The live library.** Before merge the controller reads the live NAS store, read-only, and reports what 5e-1 would place; Davey then decides per directory, for example by giving Ecchi's `Yuragi-sou no Yuuna-san - Colored` an edition key of its own, so it stays a separate edition a reader can switch to rather than a hidden spare. Nothing is written to the live store ("After the tasks", step 5).
9. Execution is subagent-driven.
10. **The task cap is ~350 calls** (AGENTS.md). The 26-task cut is merged back at its review seams into eleven tasks, each with its estimate in its heading.

## Scope: 5e-1, 5e-2 and 5e-3 (ruling 4)

This plan is **5e-1, placement by pages**. The tasks that left it, with their pre-flight fixes, are in `/home/davey/.local/state/agents/taiyaku/content-matching-5e/planning/5e-2-carry.md` (outside the repository), under a header saying which PR takes each.

- **5e-2:** directories follow their placed chapters (§4 "Series", decision 7: Tachidesk's layout, linking a title by hand, the follower's library entry); copies of one chapter by their pages (§5, decision 8: in an entry, and into a volume after an anchored copy, §4 step 2; O779's reading and library checks; Tachidesk copies competing in one edition; the match pass's derive for a `same_number` pair); ⇄ between a volume's editions and the chapters placed in it (§4 :487-489, §7).
- **5e-3:** §9's chapter lines on a volume's panel, Split (migration 045 gives `chapter_match` a split state, kept out of `replaced`'s version-bump deletion, chapter_matches.rs:400-416; notes.md:36603-36607, "5e's Split caution"), Put in a volume with its store (whether hand placements ride in the library document, "Left to the builder" :824-825), Undo, a chapter's spares listed and picked, the report's by-hand count; §6's extras and ranges as items between volumes (a work kind with an address, `SERIES_ORDER` browse.rs:1283, the cover rule, Continue's next item; design :667-669); copies linking two series with no anchor (§4 "Copies link series").
- **Deferred:** O884 (ruling 5).

| Design | On 3149857c | 5e-1 | Later |
| --- | --- | --- | --- |
| §4 step 1, anchor | no derive reads a chapter pair (O779, O864) | Tasks 2, 3, 6-9 | 5e-3: Split's `split` pairs never anchor |
| §4 step 2, a copy's anchor | none | | 5e-2 |
| §4 steps 3, 4 | none | never (ruling 1); Task 3 pins it | never |
| §4 step 5, extras, ranges, numberless by pages | every one in the entry at its place (5c) | by pages, Task 3 | 5e-3: §6's items |
| §4 "Into a volume", volume shown, spares | matching off only, by name (`join_by_name`, derive.rs:2748) | Tasks 3, 4 | |
| §4 "Series", directories follow | volumes only (`joins::follow`, joins.rs:951) | | 5e-2 |
| §4 "Copies link series" with no anchor | none | | 5e-3 |
| §4 "Hand wins", "Linking by hand" | rule literal series exists | Task 7 | 5e-2: a hand's link with the follow; 5e-3: "Put in a volume" |
| §5 copies by pages | bytes only; every other copy shows (O340 ruling 2) | unchanged | 5e-2; 5e-3: spares listed and picked (§9) |
| §6 an unplaced extra or range as an item between volumes | in the entry at its place | unchanged | 5e-3 |
| §7 a place reaches the volume's page by ⇄ | needs placement's alignment | | 5e-2 |
| §7 rows follow, volumes read | 5d (`follow`, `derive::reading`) | Tasks 1, 5 | |
| §9 chapter lines, Split, Put in a volume, Undo | none | the panel's label for a chapter placed by its pages (Task 10) | 5e-3 (migration 045) |
| §9 report | `chapters_in_entries`, `chapters_by_name` | Tasks 5, 10 | 5e-3: by hand; extras and ranges listed between volumes (design :667-669) |
| §9 `attach-chapters` retired | done by 5c-1 (`040_chapter_entry.sql:16`) | | |

## Decisions this plan makes (read before Task 1)

1. **"The current versions" are the chapter's own lookup mark.** Print fix PR 2 and O864: derive reads a pair only under the current versions, since a chapter can hold a waiting row of other versions. The current versions are `taiyaku-serve` constants (`fingerprint::VERSION`, `chapter_match::CHAPTER_SCORER_VERSION`), and derive runs from the library's scan and preview with neither. `chapter_matches::store` writes a lookup's pairs and its mark (`chapter_lookup`) under one set of versions in one transaction, so a waiting row never carries its chapter's mark's versions. A pair is read where its versions equal its chapter's mark's, and for a `same_number` pair both chapters' marks'. A placement rests on the chapter's current readable pair. A chapter not yet looked up after a version bump keeps it, its pair and its mark both of the old versions; a re-print after a bump that is not whole, which loses the chapter's mark (match_pass/chapters.rs:196, match_pass.rs:598), or a lookup that scores its pair under the bar returns it to its entry. That is narrower than a volume join, which holds until an admin splits it (the owner's 2026-12-06 ruling; joins.rs:1481), on purpose: 5e-1 has no Split, so a placement that could not drop could not be undone. Task 11's notes record it; whether a placement should hold like a volume join once Split exists goes to Davey with 5e-3. The controller checks this reading of the constraint before Task 2.
2. **Placement runs after the joins.** A volume's group is final only once `joins::apply` (derive.rs:938) has run: a volume can join another spelling's work, and its chapters go with it. `derive::placement` runs between it and `Placed::of` (:943), in both modes, as the joins do. A chapter is found by its file's digest in whichever group holds its volume's file then, as a member or a spare. In an early pass placement's groups wait for the full derive: the early pass writes no group holding bytes a member already holds (its rule 2, `fill::bytes_held`, fill.rs:393), and a chapter with a stored pair was looked up, so it is already a member.
3. **The anchor** (§4 step 1). A loose chapter in an entry group anchors in the volume named by its best readable `volume` pair where all hold: C at or above `IN_VOLUME_BAR` (0.9, chapter_matches.rs:24); `chapter_slots` at or above `MIN_SLOTS` (8, :40) and no more than `other_slots`, as the match pass's own anchor reads it (match_pass/chapters.rs:142-157: a chapter longer than its volume holds the volume rather than sitting in it, and one placed so would be due again at every change of its volumes); the volume's file sits in a group with a volume, no range end (a range book stands beside the volumes it collects) and no entry; the chapter's and the volume's directories share a library with matching on (`matches::reach`, matches.rs:127, over each file's directory and its copies'); a held chapter (decision 6) only in a volume of its own series. Best is the highest C. Two copies of one volume at an equal best C name one work, so the placement is the same either way (which pair ⇄ aligns from is 5e-2's). Where the best C is equal in two volume works, the one whose number the chapter's name reads wins (names break ties); where the name reads neither, the chapter does not anchor and stays in the entry (controller's call 3, the safe side; ruling 1 leaves no number to break it). The pair half of this decision, the bar, the slots and the length, is one function, `chapter_matches::anchors` (Task 3), which the match pass's derive count (Task 8) and the panel's label (Task 10) read too.
4. **What a placement writes.** An anchored chapter leaves its entry group for its volume's group under its own edition key, keeping its `place`, so `page_order` (derive.rs:5855) sorts the volume's chapter edition by number. Where that key holds no edition of the volume, the chapters form one. Where it holds a whole copy, the chapters join that edition as one more copy and the copy pick files them: `copy_sets::pick`'s per-edition body (copy_sets.rs:140-200) becomes `pick_edition`, which placement calls for each such edition, so the volume's own file shows (`may_show`, :791) and the chapters are its spares, or an edition of their own where a library would lose them (copies §5). Run a second time on an edition an admin picked in, the body would name the picked copy as Automatic: it writes `group.automatic` wherever a pick applies (:156-160), and `by_steps` (:874-882) then sees only the shown copy and the chapters, since the first pick's spare is inside the shown copy's `spares` and `best` drops chapter copies (:924-929). So `pick_edition` keeps the `automatic` and `shown_by` a first pick set for the key, and placement counts only the spares it adds (`pick` counts the whole edition, :206-209).
5. **Spares placement makes keep `How::Name`, and the panel reads their pair (ruling 7).** `show` (copy_sets.rs:1107) files them so, as it files a chapter `join_by_name` put beside a volume, and the fold, follow and retirement paths 5c-1 and 5d built and tested for chapters beside a volume read `name` spares (`spares_by_work`, derive.rs:4025; fold.rs:495). A `content` spare means a copy a volume pair brought from another work, whose rows the copies design keeps on that work; and `spare.how` has no value for pages without rebuilding the table (`034_copies.sql:19`). So the panel tells a chapter placed by its pages by its pair, at serve time: `copies::copies_of` gives a `name` card whose copy holds a chapter the best readable `volume` pair from it to a file of its work that `chapter_matches::anchors` accepts, and the panel reads "Placed by its pages" with its C there (Task 10). It reads the libraries as decision 3 does: the pair's two files' directories must share a library with matching on (`matches::reach`), so a chapter joined by its name where matching is off reads "Found by its name" even beside a stored pair at the bar from a time matching was on (the controller's ruling of 2026-12-13: the label says why the chapter is there). A chapter placement makes is always a `name` spare: `pick_edition` files no chapter copy `How::Content`, even under a shown copy a `by_content` link brought (`show`'s `brought`, copy_sets.rs:1124-1128, :1155-1170), so the label, which reads only `name` cards, misses none (Task 4 Part A).
6. **Hand wins.** A chapter is held where `Candidate::held_by_rule` (derive.rs:1893) or its file sits in a work whose `series_id_hand` is set. A hand title or hand volume number on the entry holds nothing: they title and number the entry, not its chapters' series. This is narrower than `joins::held` (joins.rs:1623), which also counts hand titles and volumes, because the design holds a chapter by its series only (§4 "Hand wins").
7. **Directories follow** their placed chapters: 5e-2's (ruling 4; the decision's text is in the carry file). In 5e-1 a directory's unplaced chapters stay in their own series' entry.
8. **Copies of one number** by their pages: 5e-2's (ruling 4; carry file). Until then every copy of a chapter number shows in its entry, as on main (O340 ruling 2), and a chapter anchors by its own pair alone.
9. **O766's 22 chapters stay in the entry.** The lookup that misses them is 5b's (`CHAPTER_LEADERS`, 10); 17 draw no vote for their volume, which no number of leaders recovers, and making a hinted volume a candidate would let a name rank inside a series, against the 2026-11-16 ruling. 5e-1 reads only stored pairs. The fix for one of them is an admin's Put in a volume (5e-3); O766 stays open.
10. **O768's 18 Spy x Family archives** go where their pages send them. Each paired with v04 in the chapters test; at the bar and with 8 slots or more each anchors in v04 under the Tachidesk directory's key, an edition of 18 files that holds v04's two extras eighteen times between them, never shown in place of v04's file, seen only by a reader who switches to it. They are not copies of one another: their numbers differ (§5). One under 8 slots stays in the entry at its number's place. The real-material check reads which; O768 narrows to that repetition.
11. **O875 and O881 are unchanged.** 5e-1 adds moves, not a new window: the first derive after deploy places many chapters at once, so a cancel between its writes and its tail would lose more read-through marks, each the O875 shape. Continue's choice of entry (O881) is not touched.
12. **A placed chapter takes part as a chapter, never as a volume** (pre-flight finding 1). The match pass's chapter listing drops every digest a volume work's member holds (`chapter_matches::chapters`, chapter_matches.rs:66-67, :78-87, :102-104), and `matches::participants` lists as a volume every member alone in its edition of a volume work (matches.rs:180-191). A chapter placed as a member under a key of its own (decision 4) is both. Left so, its mark is forgotten as absent (match_pass/chapters.rs:196, match_pass.rs:512-515), decision 1 then reads none of its pairs, and the next derive returns it to the entry, where it is due, while the derive after places it again: it flips on every pass and scan, and inside one pass the re-list after the pass's own derive (match_pass.rs:1137-1145) no longer ends. A volume's edition of one placed chapter is looked up as a volume, and its pairs make every unanchored chapter in its libraries due. So both listings tell a chapter by its own reading (`is_loose` on its entry, or `member.copy_chapter`, 040_chapter_entry.sql:12, which derive writes on every member of an edition alike, 1 where the edition holds a chapter: `write_spares`, derive.rs:5986), not by the work it sits in. 5c's test that the match pass lists exactly the entries' members (chapter_tests.rs:993-1092) then lists the entries' chapters and those placed in volumes (Task 2).

## Global Constraints

- **No migration.** Main ends at 044 (schema.rs:32). If a task finds it needs one, it stops and reports: the number is "045 (claim pending)". New O-numbers are "O885+ (claim pending)", claimed from the coordinator by the controller.
- **No chapter is placed by number** (ruling 1): no 5e-1 path puts a chapter in a volume without a readable pair of its own at the bar; with matching off a chapter joins its volume by name as on main (`join_by_name`, derive.rs:2748; Task 6 Part B pins it).
- **No `same_number` pair applies in 5e-1**: copies of one chapter are 5e-2's (ruling 4).
- **Names break ties only and never boost a score** (2026-11-15, 2026-11-16): a name's volume decides only between equal best C.
- **A volume's own file is always the copy shown** (2026-12-02): no chapter outranks it in any pick.
- **Hand wins** (2026-11-19): decision 6.
- **The Tachidesk directory is one edition key; one series per title inside a library; chapter entries keyed by the set of libraries reaching the directory** (O837).
- **No progress or note row is deleted** by any 5e-1 path; rows move only through `follow` (5d).
- "Directory", never "folder", in code, comments and UI.
- Clippy pedantic blocks on `--lib --bins` (#403); `#[expect(...)]` with a reason where a lint must yield.
- A code comment says why (AGENTS.md); history, measurements and the PR's story go to `docs/notes.md`.
- Every test that names a defect is watched failing with that defect applied by hand, its failing assertion recorded in EV; booleans and orderings are mutated both ways; assertions are per element (whole rows or whole lists, never a count alone).
- Fixtures put the right and the wrong answer apart: a chapter's name names another volume than its pages; a placed chapter's slot on the volume differs from its slot in the entry; a bar or slot boundary has a case on each side.
- Pair fixtures go through `chapter_matches::store` with a mark, so decision 1 holds in every derive test. The helper `volume_pair(conn, chapter, volume, c, chapter_slots, other_slots)` in `derive/placement/tests.rs` (Task 3) takes file names, reads their digests by `chapter_tests::digest_of`, and stores under one test version. It and Task 4 Part A's fixture are reached from `copies/tests.rs` (Task 10) under `#[cfg(test)]` at a `pub(crate)` path, never copied: `mod placement` is private beside `mod joins;` (derive.rs:6470-6473), so `derive` re-exports them, `placement`'s `mod tests` being `pub(in crate::derive)` as `copy_sets`' is (copy_sets.rs:1194).

## Closed decisions this plan keeps

Grepped the 403 closed rows of `docs/status.md` for punctuation, range book, omnibus, chapter copy, pick route, tie, same_number, chapter pair and Directories follow, and read the hits: O251 and O700 are unrelated, O864 is the waiting row behind decision 1, O801 is 5d's follow, and the tie hits (O152, O158, O244, O315, O724, O837) rule on nothing placement does. "version" hits 40 closed rows; only O864's was read for this.

- **5c-1** ("Content matching PR 5c-1", notes.md:36760): one reading sequence per edition key in the entry; the volume's own file always shows; the pick route refuses a chapter copy; with matching on a `vN cM` goes to the entry (`with_matching_on_it_goes_to_the_entry_even_where_its_volume_is_held`, chapter_tests.rs:1193, stays green).
- **5d**: every moved row through `follow`; ground truth, spread flags and alignment spans stay on their work and key; `waiting_rows` counted on every derive.
- **PR 3**: a held group never moves; a tie among an origin's leads moves nothing (5e-2's follow keeps it).
- **O340 ruling 2**: every chapter copy shows in the entry until a chapter-copy pair applies, which is 5e-2's; 5e-1 applies chapter-in-volume pairs only.

## Review Focus

1. A chapter whose volume a join moves to another spelling's work: it goes with the volume, and no work holds the chapter alone at the old spelling (Task 6).
2. A chapter whose directory shares no library with matching on with its volume's, or whose library has matching off while pairs stand in the store: nothing anchors (Task 6).
3. A version bump before the match pass has run: placements stand; a waiting row of other versions never anchors (Tasks 2, 3).
4. A reader midway through a chapter that placement moves, and one past it: the place lands on the volume's chapter edition at the page it named, and the volume counts read under the chapter's key (Task 5).
5. The panel: a chapter placed as a spare reads "Placed by its pages" with its C; a volume's own spare by name, a chapter joined by name with no pair, and one whose only pair is a waiting row still read "Found by its name" (Task 10).
6. A chapter the match pass's own derive places as a member: its mark stands, no listing makes it due or lists it as a volume, the pass ends, and the next scan keeps the placement (Tasks 2, 9).

---

### Task 1: Build a source edition's page order once per derive (~170 calls)

5d's review reasoned that `read_through` rebuilds the edition's page list on every call, once per position and volume; 5e collects many volumes at once (notes.md:39765-39772).

**Files:**
- Modify: `crates/taiyaku-library/src/follow.rs` (`read_through` :363-391, `page_at`), `follow/tests.rs` (its caller :856), `crates/taiyaku-library/src/derive/reading.rs` (`read_through_volumes` :251-290, `as_it_stood` :338), `derive/reading/tests.rs`.

**Interfaces:**
- Produces, in `follow`: `pub(crate) struct PageOrder` (an edition's pages in page order, each findable by its digest, occurrence and page without a scan of the list); `impl PageOrder { pub(crate) fn of(edition: &Edition) -> Self }`; `pub(crate) fn read_through(order: &PageOrder, at: &MemberPage, in_piece: impl Fn(&MemberPage) -> bool) -> bool`, the same answer as today. A `#[cfg(test)]` thread-local counts `PageOrder::of` calls, as `FOLDER_SIZINGS` (derive.rs:6401) counts folder sizings.
- `read_through_volumes` builds one `PageOrder` per (work, key) of `Before`, beside its `as_it_stood` edition.

- [ ] **Step 1: Write the failing test** in `reading/tests.rs`: `each_source_edition_is_put_in_page_order_once`, built by SQL as that file's direct `read_through_volumes` cases (:1119, :1186) are: one entry edition of four chapters, three readers placed past all of them, two volumes each filed two of its files under the key. Assert the counter reads 1 and `report.read_through` 6, and each of the six marks per element (reader, volume, slot).
- [ ] **Step 2: Run it red** (`cargo test -p taiyaku-library derive::reading -- --test-threads=8 >| EV/task1-red.log`): the counter reads 6. Note: `PageOrder::of` and its counter are Step 3's, so the red run builds `PageOrder` inside today's `read_through`, once per call, and Step 3 hoists it.
- [ ] **Step 3: Implement** `PageOrder` and the new `read_through`; `a_position_reads_through_only_a_piece_wholly_before_it` builds its order once per source.
- [ ] **Step 4: Run green**, then the crate (`EV/task1-crate.log`; read its `test result:` lines).
- [ ] **Step 5: Watch it fail against** the order built inside the per-volume loop (6) and inside the per-position loop (3); and the strict "before" turned to "at or before" (`a_position_reads_through_only_a_piece_wholly_before_it`'s b p2 case). Revert each.
- [ ] **Step 6: Commit** `follow.rs`, `follow/tests.rs`, `reading.rs`, `reading/tests.rs`: "Put a source edition in page order once per derive".

### Task 2: The chapter pairs derive may read, and a placed chapter listed as a chapter (was 2 and 3; pre-flight 1 and 3d; ~300 calls)

Two parts, a commit each. Part B is decision 12, before any placement, so the first chapter Task 3 places is listed as a chapter.

#### Part A: the chapter pairs derive may read (was 2)

**Files:**
- Modify: `crates/taiyaku-library/src/chapter_matches.rs` (after `pairs`, :493), `chapter_matches/tests.rs`.

**Interfaces:**
- Produces: `pub fn readable(conn: &Connection) -> Result<Vec<ChapterPair>, String>`: every stored pair whose `fingerprint_version` and `scorer_version` equal those of its chapter's `chapter_lookup` row, and for a `same_number` pair those of both chapters' rows (decision 1); by id; one statement. The bars, slots, readings and libraries are derive's to check (Tasks 3 and 6; 5e-2's copy step for a `same_number` pair), since only derive knows a file's current reading and directories.

- [ ] **Step 1: Write the failing tests** (rows for the waiting and mixed cases written by SQL, as the store's own tests write rows of other versions):
  - `a_pair_under_its_chapters_mark_is_readable`: one `volume` and one `same_number` pair, both marks at (3, 1): both listed, every field equal to `pairs`' row.
  - `a_waiting_row_of_other_versions_is_not_readable`: the chapter marked (3, 1), a `volume` row at (2, 1) and one at (3, 1): only the second.
  - `a_row_scored_under_another_scorer_is_not_readable`: (3, 2) against a (3, 1) mark.
  - `a_chapter_with_no_mark_has_no_readable_pair`: after `forget`.
  - `a_same_number_pair_needs_both_marks_at_its_versions`: A at (3, 1), B at (2, 1), the pair at (3, 1): none; B moved to (3, 1): the pair; and the mirror (pre-flight 3d), A at (2, 1) and B at (3, 1): none. Which side is `chapter` follows digest order (chapter_matches.rs:212-213, :302-306), so only both cases catch a check of one side's mark.
  - `a_chapter_not_looked_up_since_a_new_print_keeps_its_pairs`: mark and pair at (2, 1) while another chapter is marked (3, 1): the (2, 1) pair is listed.
- [ ] **Step 2: Run red** (`EV/task2a-red.log`).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run green**, then the crate (`EV/task2a-crate.log`).
- [ ] **Step 5: Watch them fail against:** the fingerprint version alone compared; the scorer version alone; a `same_number` pair checked against its `chapter` side's mark alone, and against its `other` side's alone; the newest mark in the store taken as current (the last test). Revert each.
- [ ] **Step 6: Commit:** "Read a chapter pair only under its chapter's own lookup".

#### Part B: a chapter in a volume's work still takes part as a chapter (was 3)

**Files:**
- Modify: `crates/taiyaku-library/src/chapter_matches.rs` (`chapters`: its doc's "Bytes a volume's member holds take no part as a chapter", :66-67, and the `volumes` set, :78-87), `crates/taiyaku-library/src/matches.rs` (`participants`: its doc, :144-150, and its statement, :180-191), `crates/taiyaku-library/src/derive/chapter_tests.rs` (`the_match_pass_lists_the_same_chapters_derive_puts_in_entries` and its doc, :993-1092), `crates/taiyaku-library/src/matches/tests.rs`.

**Interfaces:**
- No new item; `chapter_matches::chapters` and `matches::participants` keep their signatures. A member that is a chapter by its own reading (decision 12) neither keeps its bytes out of the chapter listing nor takes part as a volume. A loose file whose bytes are a volume's is still no chapter (:66-67): derive files it as a byte copy under the volume's own member, which is no chapter.

- [ ] **Step 1: Write the failing tests:**
  - `the_match_pass_lists_the_same_chapters_derive_puts_in_entries` (chapter_tests.rs:1000) becomes `the_match_pass_lists_the_entries_chapters_and_those_placed_in_volumes`, its doc saying so: after its derive, `S - c006.cbz`'s member is moved by SQL into a new edition `fan` of `S - v02.cbz`'s work with `copy_chapter` 1, as decision 4 will write it; `listed` still holds all five chapters, `in_entries` the other four. Task 3's first test crosses the same listing after a real placement. Defect: the `volumes` set as on 3149857c (every member of a volume work), which drops c006.
  - In `matches/tests.rs`, `a_chapter_alone_in_its_edition_of_a_volume_work_takes_no_part_as_a_volume`: v02's work holds `raw` = [`S - v02.cbz`] and, moved by SQL as above, `fan` = [`S - c006.cbz`], both printed whole: `participants` lists v02's file and not c006's, per element (digest, work, key). Defect: `participants`' statement as on 3149857c, which lists both.
- [ ] **Step 2: Run red:** `cargo test -p taiyaku-library -- --test-threads=8 the_match_pass_lists a_chapter_alone_in_its_edition >| EV/task2b-red.log`.
- [ ] **Step 3: Implement** both by one reading of a chapter, each doc saying why.
- [ ] **Step 4: Run green, then the workspace** (`EV/task2b-ws.log`): `taiyaku-serve`'s match pass reads both listings.
- [ ] **Step 5: Watch them fail against** each listing's change reverted alone. Then empty the `volumes` set and name the test that goes red for the byte-copy reason (:66-67), or report that none does. Revert each.
- [ ] **Step 6: Commit:** "List a chapter placed in a volume as a chapter".

### Task 3: Anchor a chapter in the volume its pages pair with, at its bar (was 4 and 5; pre-flight 3g and 9; ~320 calls)

Two parts, a commit each.

#### Part A: the anchor and the move (was 4)

**Files:**
- Create: `crates/taiyaku-library/src/derive/placement.rs`, `derive/placement/tests.rs`.
- Modify: `crates/taiyaku-library/src/derive.rs`: `mod placement;` beside `mod joins;` (:6472); the call between `joins::apply` (:938) and `Placed::of` (:943). `crates/taiyaku-library/src/chapter_matches.rs` (`anchors`, beside Task 2's `readable`).

**Interfaces:**
- Consumes: `chapter_matches::readable` and Task 2's listing.
- Produces, in their final forms for 5e-1 (later tasks add rules inside them, not parameters):
  - In `chapter_matches`: `pub fn anchors(pair: &NewChapterPair) -> bool`, decision 3's pair half: a `volume` pair at or above `IN_VOLUME_BAR` whose `chapter_slots` is at or above `MIN_SLOTS` and no more than its `other_slots`. Placement and Task 10's label read it with a stored pair's `&pair.new`, and Task 8's derive count with the pairs a lookup stores: the bar's one definition.
  - In `derive::placement`: `pub(super) fn place_chapters(conn: &Connection, groups: BTreeMap<GroupKey, Group>, setup: &Setup, report: &mut DeriveReport) -> Result<BTreeMap<GroupKey, Group>, String>`: decisions 2 to 4. `setup` gives `frozen` (Task 4); `report` takes the spares Task 4 Part B counts and Task 5's counts; its `#[expect]` names Task 4 Part B, the first to write it. Its anchors stay private to the module, holding what the move reads (the chapter's digest, its volume file's digest, the pair's C, and the group and key the chapter goes to); 5e-2 returns them (carry file). A parameter no task reads yet carries `#[expect(unused_variables, reason = ..)]` naming the task that reads it, which removes it.
  - The helper `volume_pair` (Global Constraints).
- Until Task 4, a chapter whose key holds a whole copy of its volume stays in its entry; Task 4's first test moves it.

- [ ] **Step 1: Write the failing tests** in `placement/tests.rs`. Volumes under `raw/S/` (key `raw`), chapters under `fan/S/` (key `fan`), one library, matching on, unless a test says otherwise; files of 3 pages unless named; pairs of 10 chapter slots against 30 volume slots.
  - `a_chapter_whose_pages_pair_with_a_volume_goes_into_it_under_its_own_key`: `S - c001.cbz` pairs `S v01.cbz` at 0.95: v01's work holds `raw` = [`S v01.cbz`] and `fan` = [`S - c001.cbz`], its hub `raw`; S holds no entry; `chapter_matches::chapters` still lists c001. Defect: no placement (c001 in the entry).
  - `the_highest_c_wins`: pairs with v01 at 0.91 and v02 at 0.97, stored v02 first: in v02; stored v01 first: in v02. Defects: the lowest C taken; the first stored pair taken.
  - `chapters_in_one_volume_sit_in_number_order` (pre-flight 3g): `S - c002.cbz`, `S - c001.cbz` and `S - Bonus c003.cbz`, which sorts first by path (check that `chapter_name` reads it as chapter 3 before relying on it), all anchoring v01, their pairs stored c003 first: v01's `fan` = [c001, c002, Bonus c003]. Defects: members in path order; in the order their pairs were stored.
  - `an_extra_a_range_and_a_numberless_chapter_anchor_by_their_pages`: `S - c010.5.cbz`, `S - c011-012.cbz` and a numberless `Oneshot.cbz` each pair v02. A name with no number is a chapter only in Tachidesk's layout (`Resolved::is_chapter`, rules.rs:344-346; tachidesk_tests.rs:49-105), so the oneshot sits in that layout below the `fan` directory, `fan/mangas/MangaDex (EN)/S/Oneshot.cbz` (tachidesk_tests.rs:4-5), keyed `fan` (check the key derive gives it before relying on it): v02's `fan` = [c010.5, c011-012, Oneshot] by place, the range's member carrying no chapter number; `S - c013.5.cbz` with no pair stays in the entry. Defect: only a chapter with a number anchors.
- [ ] **Step 2: Run red** (`EV/task3a-red.log`): `cargo test -p taiyaku-library derive::placement -- --test-threads=8`.
- [ ] **Step 3: Implement** the anchor (decision 3's C, best, and the volume's group) and the move (decision 4, where the key holds no edition of the volume).
- [ ] **Step 4: Run green**, then `cargo test --workspace -- --test-threads=8 >| EV/task3a-ws.log`. Every test of `chapter_tests.rs`, `tachidesk_tests.rs` and `fill/tests.rs` stays green unchanged: none stores a chapter pair.
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Place a loose chapter in the volume its pages pair with".

#### Part B: what a pair must be to anchor (was 5)

**Files:**
- Modify: `derive/placement.rs`, `derive/placement/tests.rs`, `chapter_matches.rs` (`anchors`).

**Interfaces:**
- Consumes: Part A's `place_chapters`, `anchors` and `volume_pair`.

- [ ] **Step 1: Write the failing tests:**
  - `a_pair_exactly_at_the_bar_anchors_and_one_under_it_does_not`: 0.9 into v01; 0.8999 in the entry. Defect: the comparison at `IN_VOLUME_BAR`.
  - `a_chapter_under_eight_slots_never_anchors` (ruling 1): 7 slots at C 1.0 in the entry at its place; 8 slots into v01. Defect: the comparison at `MIN_SLOTS`.
  - `a_chapter_longer_than_its_volume_does_not_anchor` (decision 3, pre-flight 9): 12 chapter slots against 12 volume slots into v01; 13 against 12 in the entry. Defects: the length check dropped; made strict.
  - `a_number_places_no_chapter` (ruling 1): c001 and c003 anchor in v01, c002 has no pair: c002 alone in the entry, at slot 0 there. Defect: a chapter between two anchors in one volume placed there (§4 step 3).
  - `a_waiting_row_of_other_versions_places_nothing` (decision 1): the only pair at the bar is of other versions than its chapter's mark: the entry. Defect: `chapter_matches::pairs` read in place of `readable`.
- [ ] **Step 2: Run red** (`EV/task3b-red.log`).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run green, then the workspace** (`EV/task3b-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1, the comparisons at the bar, at `MIN_SLOTS` and at the length each mutated both ways. Revert each.
- [ ] **Step 6: Commit:** "Hold an anchor to its bar, its slots and its volume's length".

### Task 4: A chapter under its volume file's key is the volume's spare, and an admin's pick stands (was 8 and 9; pre-flight 2; ~280 calls)

Two parts, a commit each.

#### Part A: the chapter beside its volume's own copy (was 8)

**Files:**
- Modify: `crates/taiyaku-library/src/derive/copy_sets.rs` (`pick`'s loop body, :140-200, becomes `pick_edition`), `derive/placement.rs`, `placement/tests.rs`.

**Interfaces:**
- Produces: `pub(super) fn pick_edition(..)` in `copy_sets`, taking what the body reads; `pick` calls it with no change of behaviour. Where that is `pick`'s per-derive state (`Known`, `Reach`, `by_content`'s links), placement builds it once per derive, and the types it needs become `pub(super)`.
- Consumes: `place_chapters`' `setup.frozen`.

- [ ] **Step 0: Read** `copy_sets::pick` (:111-216) and `show` (:1107-1191). Extract `pick_edition` and run `cargo test -p taiyaku-library derive::copy_sets -- --test-threads=8 >| EV/task4a-extract.log` green before anything else. Then probe a second run: call the body twice per edition in `pick`, run `derive::copy_sets` and `derive::chapter_tests` (`EV/task4a-probe.log`), record which tests change, and revert the probe. No suite of derive's stores a chapter pair, so no existing test runs the body twice; Part B pins what the probe finds.
- [ ] **Step 1: Write the failing tests** on one fixture, which Task 10 reuses (Global Constraints): `S - c001.cbz` under `raw/S/` pairing `S v01.cbz` at 0.95, its pages taller than the volume's, planted as `page_height` rows by `copies::put_height` (copies.rs:166), since derive measures no height for an edition of one copy (derive.rs:1596-1611):
  - `under_the_volume_files_key_a_chapter_is_a_spare_of_the_volume`: v01's `raw` shows [`S v01.cbz`] with the chapter its spare (`how` `name`, decision 5); no `fan` edition; no entry. Defects: `best`'s whole-copy filter (copy_sets.rs:925-929) bypassed together with `may_show` (:791) for a placed chapter (the taller chapter shown); the chapter left in the entry (Task 3's interim rule).
  - Where the fixture can reach it, `a_chapter_beside_a_copy_a_pair_brought_is_a_name_spare` (decision 5): v01's shown copy brought from another spelling's work by a stored volume pair, the chapter placed beside it: its spare's `how` `name`, with no pair. Defect: `show`'s `brought` (copy_sets.rs:1124-1128) applied to the chapter copy (a `content` spare). Where it cannot, the report says so and Task 11's notes record the limit.
- [ ] **Step 2: Run red** (`EV/task4a-red.log`).
- [ ] **Step 3: Implement** decision 4's whole-copy case through `pick_edition`.
- [ ] **Step 4: Run green, then the workspace** (`EV/task4a-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "File a placed chapter beside its volume's own copy".

#### Part B: a placement keeps an admin's pick and counts only its own spares (was 9)

**Files:**
- Modify: `derive/copy_sets.rs` (`pick_edition`), `derive/placement.rs`, `placement/tests.rs`.

**Interfaces:**
- Consumes: Part A's `pick_edition`; `crate::copies`' picks as the copy-pick tests set them (`copy_sets/tests.rs`).
- Note: `chapter_tests::digest_of` reads `member` only (chapter_tests.rs:108-115), and a copy picked out of view, or any chapter once it is a spare, is no member: read a file that may be a spare by `digest_at` (:99, from `scan_entry`), `volume_pair`'s lookups included.

- [ ] **Step 1: Write the failing tests** on one fixture: two whole copies of v01 under `raw`, `S v01.cbz` at 1800 px and `S v01 [scan].cbz` at 1200 px, so Automatic shows the first; an admin's pick of the second; a chapter under `raw/S/` pairing `S v01 [scan].cbz` at 0.95.
  - `a_chapter_placed_beside_an_admins_pick_keeps_the_pick_and_its_automatic`: v01's `raw` shows `S v01 [scan].cbz`, `edition.automatic` names `S v01.cbz`, `shown_by` `pick`, and its spares are `S v01.cbz` and the chapter; every other column of the edition is as a derive without the chapter's pair writes it. Defect: the second run's Automatic written over the first's (it names the picked copy).
  - `placement_counts_only_the_spares_it_adds`: `report.spares` is one more than the same derive's without the chapter's pair, and `merged` equal. Defect: `pick`'s whole-edition count (:206-209) added again.
- [ ] **Step 2: Run red** (`EV/task4b-red.log`).
- [ ] **Step 3: Implement** (decision 4's last sentence).
- [ ] **Step 4: Run green, then the workspace** (`EV/task4b-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Keep an admin's pick when a chapter joins its edition".

### Task 5: The counts in the report, the serve JSON and the CLI, and a derive's promises across a placement (was 7 and 13; ~300 calls)

Two parts, a commit each.

#### Part A: the counts (was 7)

**Files:**
- Modify: `crates/taiyaku-library/src/derive.rs`: `DeriveReport` gains `chapters_by_pages: usize` beside `chapters_by_name` (:195), and `chapters_in_entries` (:192) counts the chapters left in an entry after placement, once per primary (ruling 1; its count at :2931 moves or is corrected there). `derive/placement.rs`, `placement/tests.rs`. `crates/taiyaku-serve/src/config_api.rs` (`derive_report_json` :1549, destructured with no `..`) and its tests; `crates/taiyaku-cli/src/library.rs` (`derive_summary` :974, its doc :932) and `library/tests.rs`. One commit: the new field breaks the serve's destructure.

**Wording** (rulings 1 and 6): the CLI line gains ", {} chapters placed in a volume by their pages", printed only when not 0, between its two chapter clauses, and `chapters_in_entries`' clause (library.rs:981-986) becomes ", {} chapters left in their series' chapter entry", both in the shape of their neighbours; the doc's list of clauses printed only when not 0 (:932) names `chapters_by_pages`, and the test pinning the old words (library/tests.rs:1877) takes the new. `DeriveReport`'s field docs follow: `chapters_in_entries` (derive.rs:191) counts the chapters left in their series' chapter entry after placement, and `chapters_by_pages` the chapters placed in a volume by their pages, as a member or a spare, each once per primary.

- [ ] **Step 1: Write the failing tests:**
  - `placement_counts_the_chapters_it_placed_and_those_it_left`: c001 and c002 anchor in v01, c003 has no pair: `(chapters_by_pages, chapters_in_entries)` = (2, 1). Defect: `chapters_in_entries` counted before placement (3). Task 6's two-directory test pins a chapter counted once, not once per directory.
  - In `config_api`'s tests: `derive_report_json` carries `chapters_by_pages`. Defect: the field sent under another key.
  - In `library/tests.rs` beside `derive_summary`'s others (:1873): the line names the chapters placed by their pages where there are any, and not at 0. Defect: the clause missing, or printed at 0.
- [ ] **Step 2: Run red** (`EV/task5a-red.log`): the placement, serve and cli tests named.
- [ ] **Step 3: Implement** the counts and their JSON and CLI clauses.
- [ ] **Step 4: Run green, then the workspace** (`EV/task5a-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Count the chapters placed by their pages and those left in an entry".

#### Part B: readers follow a placement, and a derive keeps its promises (was 13)

**Files:**
- Modify: `derive/placement/tests.rs`; `derive/placement.rs` and `derive.rs` only if a test goes red.

**Interfaces:**
- Consumes: 5d's `reading::follow_chapters` and `read_through_volumes` (derive.rs:1221-1222), which act on any chapter a derive files on another work under its key; `chapter_tests::readers_rows` (:822); `preview` as `the_rule_preview_places_a_loose_chapter_in_its_entry_without_keeping_it` (chapter_tests.rs:517) drives it.

- [ ] **Step 1: Write the tests** (each expected to pass on Part A's code; a red one is a defect to fix here):
  - `a_place_in_a_chapter_placed_by_its_pages_follows_it_into_the_volume`: the entry's `fan` = [c001, c002], 2 pages each; a place and a note on c002 page 1 (slot 3); then c002's pair to v01 is stored and a derive runs: both rows on v01's `fan` edition at slot 1, anchors unchanged, `waiting_rows` 0.
  - `a_position_past_placed_chapters_counts_the_volume_read`: the entry [c001, c002, c003]; a reader at c003 page 1; c001 and c002 anchor in v01: (v01, `fan`) holds a position at its last slot with end evidence and the reader's `updated`; `read_through` 1; a reader at c001 page 0 marks nothing.
  - `a_second_derive_after_a_placement_writes_nothing`, read as `a_second_derive_writes_nothing` (chapter_tests.rs:322) reads it: `work`, `edition`, `member`, `spare`, `progress` and `note` byte-identical, and the second report's placement counts equal the first's.
  - `the_rule_preview_shows_a_placement_without_keeping_it`: a preview whose rule names the chapters' series: its report counts the placement; every table after it equals before. Defect: placement skipped under the preview's documents policy (the report counts nothing).
- [ ] **Step 2: Run them** (`EV/task5b.log`); fix any red one in `placement.rs` and say which in the report.
- [ ] **Step 3: Watch them fail against:** `follow_chapters`' call removed; `read_through_volumes`' removed; `chapters_by_pages` counted only when a chapter moves, so the second report reads 0 (a standing placement is counted on every derive, as `DeriveReport::joined` is); placement skipped under the preview's documents policy. Revert each.
- [ ] **Step 4: Commit:** "Pin readers and a second derive across a placement".

### Task 6: Where the volume's file must sit, and libraries with matching on (was 6 and 12; pre-flight 3h; ~310 calls)

Two parts, a commit each. Both read Task 5's counts.

#### Part A: where the volume's file must sit (was 6)

**Files:**
- Modify: `derive/placement.rs`, `derive/placement/tests.rs`.

**Interfaces:**
- Consumes: Task 3's `place_chapters`; Task 5's counts; `chapter_tests::shelved_in` (chapter_tests.rs:1097).

- [ ] **Step 1: Write the failing tests:**
  - `a_range_book_is_no_anchor`: the chapter pairs `S v01-03.cbz` at 0.99 and `S v02.cbz` at 0.92: in v02; with the range book's pair alone: in the entry. Defect: a range book allowed.
  - `a_pair_whose_volume_file_is_gone_or_in_an_entry_places_nothing` (pre-flight 3h): the chapter pairs `S v01.cbz` at 0.95, then v01's file is deleted and the tree scanned: the chapter in the entry; in a second case the file is renamed `S - c050.cbz`, a loose chapter in the entry: the chapter in the entry. Defects: a pair's volume taken without finding the group holding its file; an entry's group taken as a volume's.
  - `a_chapter_held_in_two_libraries_directories_anchors_once`: the chapter's bytes under two directories of two libraries, both with matching on and both reaching the volume: one member on v01, and `(chapters_by_pages, chapters_in_entries)` = (1, 0). Defects: one member per directory; a placed chapter counted once per directory (2).
  - `a_chapter_goes_with_its_volume_where_a_join_moves_it`: `raw/S/S v01.cbz` and `en/T/T v01.cbz`, a stored volume pair at V 0.95 joining them, the fixture checked to make S's file the guest; `fan/S/S - c001.cbz` pairs `S v01.cbz`: the chapter's `fan` edition is on the work holding both volume files; no work holds the chapter alone. Defect: placement before `joins::apply`, keyed by the staged group.
  - `two_tachidesk_sources_chapters_in_one_volume_are_one_edition` (design, "Checks" :790-791; from the carry file's Task 15, needing no follow since both chapters pair v01 directly): `Tachidesk/mangas/MangaDex (EN)/S/Chapter 1.cbz` and `Tachidesk/mangas/Mangakakalot (EN)/S/Chapter 2.cbz`, each pairing `S v01.cbz` at 0.95: v01's work holds one `Tachidesk` edition [Chapter 1, Chapter 2] (O837: the Tachidesk directory is one edition key); S holds no entry. Defect: one edition per source directory.
- [ ] **Step 2: Run red** (`EV/task6a-red.log`).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run green, then the workspace** (`EV/task6a-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Anchor only in a volume's group as the joins left it".

#### Part B: an anchor keeps to libraries with matching on (was 12)

**Files:**
- Modify: `derive/placement.rs`, `derive/placement/tests.rs`.

**Interfaces:**
- Consumes: `matches::reach` (matches.rs:127); `chapter_tests::matching_off` (chapter_tests.rs:1116), `shelved_in` (:1097).

- [ ] **Step 1: Write the failing tests:**
  - `with_matching_off_no_pair_places_a_chapter`: pairs stored at C 1.0, the library's matching off: `S - c001.cbz` in the entry, `S - v01 c002.cbz` joined to v01 by name as on main; `(chapters_by_pages, chapters_by_name)` = (0, 1). Defect: the library check dropped (c001 in v01).
  - `a_chapter_and_a_volume_sharing_no_matching_library_stay_apart`: chapters in library A, volumes in library B, both matching on: the entry; then B linked to the chapters' directory: in v01. Defects: the library check dropped; made "either side's library" in place of a shared one.
  - `a_volume_only_a_library_with_matching_off_reaches_is_no_anchor`: the same with B's matching off and B linked to the chapters' directory: the entry. Defect: every library's reach read, matching on or off.
- [ ] **Step 2: Run red** (`EV/task6b-red.log`).
- [ ] **Step 3: Implement** decision 3's library check.
- [ ] **Step 4: Run green, then the workspace** (`EV/task6b-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Keep an anchor to libraries matching by content".

### Task 7: Hand wins, and a name breaks only a tie of pages (was 10 and 11; ~280 calls)

Two parts, a commit each.

#### Part A: hand wins: an anchor keeps to its series (was 10)

**Files:**
- Modify: `derive/placement.rs`, `derive/placement/tests.rs`.

**Interfaces:**
- Consumes: `Candidate::held_by_rule` (derive.rs:1893); `work.series_id_hand`.

- [ ] **Step 1: Write the failing tests:**
  - `a_chapter_a_literal_series_rule_holds_anchors_only_in_its_series`: a rule with a literal `set_series` "S" on `fan/`; the chapter pairs `T v01.cbz` at 0.99 and `S v01.cbz` at 0.91: in S v01; with the T pair alone: in S's entry. Defect: the held check dropped (in T v01).
  - `an_admin_series_on_the_entry_holds_its_chapters`: `series_id_hand` set on S's entry; the chapter pairs T v01 alone: in S's entry. Defect: the held check reading the rule alone.
  - `a_hand_title_on_the_entry_holds_nothing`: `title_hand` set; the chapter pairs T v01: in T v01 (decision 6). Defect: the held check widened to `joins::held` (joins.rs:1623).
- [ ] **Step 2: Run red** (`EV/task7a-red.log`).
- [ ] **Step 3: Implement** decision 6.
- [ ] **Step 4: Run green, then the workspace** (`EV/task7a-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Hold a chapter to the series a hand gave it".

#### Part B: a name breaks only a tie of pages (was 11)

**Files:**
- Modify: `crates/taiyaku-library/src/derive.rs`: `Candidate` gains `volume_hint: Option<f64>`, the volume a loose chapter's name reads, set where `classify` (:2561) stages it loose (the literal at :2688); the six test literals that build a `Candidate` take it too: `derive/copy_sets/tests.rs:2111`, `derive/joins/tests.rs:7001`, `derive/tests.rs:7869`, :7984, :10862, :10955. `derive/placement.rs`, `derive/placement/tests.rs`.

- [ ] **Step 1: Write the failing tests:**
  - `a_chapter_goes_where_its_pages_put_it_not_where_its_name_does`: `S - v01 c009.cbz` pairs `S v02.cbz` at 0.95, with v01 and v02 both in the library: in v02. Defect: the name's volume preferred over the pages'.
  - `an_equal_best_c_goes_to_the_volume_the_name_reads`: `S - v02 c009.cbz` pairs v01 and v02 at 0.95: in v02; `S - v01 c009.cbz` on the same pairs: in v01. Defects: the tie given to the earlier volume; to the later.
  - `an_equal_best_c_the_name_does_not_break_waits_in_the_entry`: `S - c009.cbz`, and `S - v03 c009.cbz`, each pairing v01 and v02 at 0.95: both in the entry. Defects: the tie given to the earlier volume; to the later.
- [ ] **Step 2: Run red** (`EV/task7b-red.log`).
- [ ] **Step 3: Implement** decision 3's tie.
- [ ] **Step 4: Run green, then the workspace** (`EV/task7b-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Let a chapter's name break only a tie of its pages".

### Task 8: The match pass derives once a chapter pair reaches its bar (was 19 and 20; pre-flight 3f; ~290 calls)

The pass derives only where a volume pair reached the bar, before the chapters are looked up (match_pass.rs:386-398), since no derive read a chapter pair; `chapter_pairs_join_nothing_and_start_no_derive` (match_pass/chapter_tests.rs:514) pins that. From Task 3 a derive reads them, so without this a placement would wait for the next scan.

Two parts, a commit each.

#### Part A: the chapter derive (was 19)

**Files:**
- Modify: `crates/taiyaku-serve/src/match_pass.rs` (module doc :17-21, "no derive reads them"; `coordinate` :386-398), `crates/taiyaku-serve/src/match_pass/chapters.rs` (where a chapter's lookup is stored), `match_pass/chapter_tests.rs`.

**Interfaces:**
- Produces: the chapter lookups count the pairs they store (`found`, match_pass/chapters.rs:249) that `chapter_matches::anchors` accepts (Task 3: the bar, the slots and the length, one definition), so a pair longer than its volume starts no derive that would place nothing. A `same_number` pair starts no derive: 5e-1 applies no copy pair, and 5e-2's copy step adds it to the count (carry file). After `looking.chapters()`, `coordinate` derives once through `derive_aside` where that count is above 0, as it does for volume pairs. `derived` (match_pass.rs:371) is set at :396 by the volume derive; the chapter derive can only set it, never clear it, or `what_next` (:1132-1146) misses the volume derive's re-list. A pair re-scored under its bar is read off at the next derive, as a volume join is. The volume derive stays first (`a_volume_pair_at_the_bar_is_derived_before_a_chapter_is_looked_up`, :646, stays green). Any other `match_pass/chapter_tests.rs` test whose chapter now pairs at its bar sees one more derive; each that changes its answer is named in the report with why.

- [ ] **Step 1: Write the failing tests:**
  - `chapter_pairs_join_nothing_and_start_no_derive` becomes `chapter_pairs_at_their_bars_derive_once_the_chapters_are_looked_up`, on its fixture (v02, Official's and VIZ's chapter 12, three pairs at C 1.0) with VIZ's directory under a key of its own, `viz` (its `Shelved` tuple's key; decision 12's case; Task 9 crosses the next listing): one derive, after the last chapter's lookup in the event order; v02's work shows the volume file under `en` with Official's chapter 12 its spare, and holds `viz` = [VIZ's chapter 12]; no entry holds a chapter 12; then `a_second_derive_writes_nothing`. Defects: no chapter derive; the chapter derive moved before the chapter lookups.
  - `a_volume_derive_beside_a_chapter_under_its_bar_lists_again`: on a variant of `a_volume_pair_beside_a_chapter` (match_pass/chapter_tests.rs:621-641) whose chapter holds 7 of the raw's pages (under `MIN_SLOTS`) or pages that put its C between `FLOOR` and `IN_VOLUME_BAR` (as :920-933 plants it), the fixture asserted (the volume pair at its bar, the chapter's pair stored and under its bar or its slots): the pass derives once and lists again after its derive. That fixture as it stands holds the raw's first 20 pages in its chapter, C 1.0, so the chapter derive would answer true and the defect leave `derived` true. Defect: the chapter step's answer assigned over `derived`.
- [ ] **Step 2: Run red** (`cargo test -p taiyaku-serve match_pass:: -- --test-threads=8 >| EV/task8a-red.log`).
- [ ] **Step 3: Implement**, and the module doc's last paragraph.
- [ ] **Step 4: Run green, then the workspace** (`EV/task8a-ws.log`).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Derive once a chapter pair reaches its bar".

#### Part B: only a pair at its bar starts it (was 20)

Part A's test, every C 1.0 and every chapter of 20 slots, catches no defect in the count's bar or slots; these fixtures sit on either side of them.

**Files:**
- Modify: `crates/taiyaku-serve/src/match_pass/chapter_tests.rs`; `match_pass/chapters.rs` only if a test goes red.

**Interfaces:**
- Consumes: Part A's count; `COPY_BAR` (0.5667), `IN_VOLUME_BAR` (0.9) and `MIN_SLOTS` (8).

- [ ] **Step 1: Write the tests** (three new tests; each asserts its fixture, the 0.8 pair and the 7-slot pair stored at those figures, or a lookup that stores nothing would pass both):
  - `a_volume_pair_between_the_bars_starts_no_derive`: a chapter sharing about 0.8 of its pages with v02, 8 slots or more: no derive. Defect: the bars swapped (a volume pair read against `COPY_BAR`), which only a C between the two bars catches.
  - `a_copy_pair_starts_no_derive`: two chapter 12s in no volume, sharing all their pages (C 1.0), 8 slots or more each: no derive, since 5e-1 applies no copy pair (5e-2 makes this `a_copy_pair_between_the_bars_starts_one`, carry file). Defect: a `same_number` pair counted at `COPY_BAR`.
  - `a_pair_under_eight_slots_starts_no_derive`: a 7-page chapter wholly inside v02 (C 1.0, 7 slots): no derive. Defects: `MIN_SLOTS` not read; every stored pair counted.
- [ ] **Step 2: Run them** (`EV/task8b.log`); fix any red one in `match_pass/chapters.rs` and say which in the report.
- [ ] **Step 3: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 4: Run the workspace** (`EV/task8b-ws.log`).
- [ ] **Step 5: Commit:** "Start the chapter derive only for a pair at its bar".

### Task 9: The match pass across a placement (was 21; decision 12; ~200 calls)

**Files:**
- Modify: `crates/taiyaku-serve/src/match_pass/chapter_tests.rs`; `chapter_matches.rs` and `matches.rs` only if a test goes red.

**Interfaces:**
- Consumes: Task 2's listings; Task 8's derive and fixture.

- [ ] **Step 1: Write the tests:**
  - `a_chapter_the_pass_places_keeps_its_mark_and_the_pass_ends`: on Task 8's fixture, after the pass's chapter derive: the pass lists once more and ends (one chapter derive, then one listing, in the event order); both chapter 12s' marks unchanged (`marks`); no chapter due; `matches::participants` lists v02's file and not VIZ's chapter 12; `content_match` unchanged. The test bounds its wait, so a pass that keeps listing fails it rather than hanging. Defects: Task 2's change to `chapters` reverted (VIZ's mark forgotten, so VIZ is listed nowhere and the pass stores and derives nothing more; the `marks` assertion catches it, and the next test's scan is what moves it back); Task 2's change to `participants` reverted (VIZ's chapter 12 looked up as a volume).
  - `a_scan_after_the_pass_keeps_the_placement`: then a derive as a scan runs it, and the pass kicked again: VIZ's chapter 12 still in v02's `viz` edition, and the pass looks nothing up, as `a_pass_with_nothing_changed_looks_no_chapter_up_and_writes_nothing` (:1550) checks. Defect: Task 2's change to `chapters` reverted.
- [ ] **Step 2: Run them** (`EV/task9.log`); fix any red one and say which in the report.
- [ ] **Step 3: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 4: Run the workspace** (`EV/task9-ws.log`).
- [ ] **Step 5: Commit:** "Keep a placed chapter's mark across the pass and the next scan".

### Task 10: The scan report's rows, and a chapter placed by its pages on the panel (was 25; rulings 6 and 7; ~310 calls)

Two parts, a commit each. The labels are rulings 6 and 7's. The design has the owner decide UI by trying it (§9, :673-675): Davey tries the rows and the panel's label on the real-material check's server before merge ("After the tasks", step 4), and a wording he changes is a fix commit.

#### Part A: the scan report's rows (was 25)

**Files:**
- Modify: `web/src/config.ts` (`Derived`, :269-270: `chapters_by_pages`), `web/src/ScanReport.tsx` (the `Count` rows :433-440), `web/tests/support/derive.ts`, `web/tests/ScanReport.test.tsx` (:28-29, :110-118, :123-128), and every other fixture listing `Derived`' fields: `web/tests/Config.browser.test.tsx` (:239), `RemoveRoot.test.tsx` (:48), `RootRow.test.tsx` (:818), `RuleEditor.test.tsx` (:103).

Note: `draws every field of both reports` (ScanReport.test.tsx:110-118) counts every field: its `toHaveLength(66)` and its comment's derive count ("forty-nine from the derive", the fiftieth `kept_seed_rule`) each go up by one.

- [ ] **Step 1: Write the failing tests:** the rows in order `chapters_by_pages`, `chapters_by_name`, `chapters_in_entries`, each with its count and ruling 6's label ("Chapters placed in a volume by their pages", "Chapters joined to their volume by name", "Chapters left in their series' chapter entry"), drawn at 0 as their neighbours are.
- [ ] **Step 2: Run red:** `./node_modules/.bin/vitest run --reporter=default tests/ScanReport.test.tsx` from `web/`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run green.** Part B runs the web gate for both parts.
- [ ] **Step 5: Watch them fail** with two rows swapped and one label altered.
- [ ] **Step 6: Commit:** "Show the chapters placed by their pages and those left in an entry".

#### Part B: a chapter placed by its pages on the panel (ruling 7)

**Files:**
- Modify: `crates/taiyaku-library/src/copies.rs` (`CopyCard`, :225-252; `copies_of`, :262), `copies/tests.rs`; `crates/taiyaku-serve/src/library_api.rs` (`copy_json`, :476-492, and its doc), `library_api/tests.rs` (the card's keys, :3456, and its row type, :3472); `web/src/library.ts` (`CopyCard`, :93), `web/src/VolumePanel.tsx` (`foundBy`, :212-218), `web/tests/Series.test.tsx` (the labels, :2998-3016), and each fixture building a `CopyCard` that the type change breaks (`Series.test.tsx`, `Library.test.tsx`, `SeriesGrid.test.tsx`, `Series.panel.browser.test.tsx`, `scrollKeeper.browser.test.tsx`).

**Interfaces:**
- Consumes: `chapter_matches::readable` (Task 2) and `anchors` (Task 3); Task 4 Part A's fixture and `volume_pair`, reached as the Global Constraints say.
- Produces: `CopyCard.placed: Option<(i64, f64)>`: on a card whose `how` is `Name` and whose copy holds a chapter (`chapter`), the id and C of the best readable `volume` pair from its digest to a file of its work, a member or a spare, that `anchors` accepts and whose two files' directories a library with matching on reaches (`matches::reach`, as decision 3 requires of an anchor); `None` on every other card. A chapter joined by its name where matching is off keeps "Found by its name" even beside a stored pair at the bar (controller's ruling 2026-12-13: the label says why the chapter is there). A shown file and a spare alike: a placed chapter's own edition shows its file beside a byte copy's spare. The JSON card carries `placed` as `{id, c}` or `null`. The panel's `foundBy` reads "Placed by its pages · 0.95" (C to two decimals, as "Matched by content · 0.97" gives V) on a `name` card with `placed`, and "Found by its name" on one without. `SetCard` is unchanged: a set's editions are linked by a content pair, which no placement makes.

- [ ] **Step 1: Write the failing tests:**
  - In `copies/tests.rs`, `a_chapter_placed_by_its_pages_carries_its_pair`: Task 4's fixture (`S - c001.cbz` under `raw/S/` pairing `S v01.cbz` at 0.95), derived: the chapter's card has `how` `name` and `placed` = (that pair's id, 0.95); `S v01.cbz`'s card `None`. Defect: `placed` never set.
  - `a_placed_chapter_shown_in_its_own_edition_carries_its_pair`: `fan/S/S - c001.cbz` pairing `S v01.cbz` at 0.95, placed in v01 under `fan` (Task 3's shape), its bytes also at a second path that derive files as a `bytes` spare under it, so `copies_of` lists the edition (it lists only editions holding a spare, copies.rs:281): the shown chapter's card (`how` `name`) has `placed` = (its pair's id, 0.95); the byte copy's card (`how` `bytes`) `None`. Defect: `placed` set on spares alone.
  - `a_chapter_joined_by_its_name_carries_no_pair`: matching off, `raw/S/S - v01 c002.cbz` filed beside v01's `raw` copy by name, no pair stored: `None`; then the library's matching switched on by SQL after the derive and before `copies_of`, so the library check passes and only the pair decides, with only a waiting row of other versions at 0.95: `None`. Defect: `chapter_matches::pairs` read in place of `readable`.
  - `a_pair_under_the_bar_or_to_another_work_labels_nothing`: the same by-name spare with matching switched on as above, its pair stored at 0.89: `None`; its pair at 0.95 to `raw/T/T v01.cbz` of another work in the same library: `None`. Defects: `anchors` not read; a pair to any work's file read. With matching left off, the library check (`matches::reach`, matches.rs:127-142) answers `None` first and neither defect could fail.
  - `a_chapter_joined_by_name_where_matching_is_off_is_not_labelled_placed`: matching off, the by-name spare of `a_chapter_joined_by_its_name_carries_no_pair`, with a readable pair at 0.95 to v01's file stored (as one left from when matching was on): `None`. Defect: the library test not read.
  - In `library_api/tests.rs`: the card's keys gain `placed`, and a placed chapter's card carries `{id, c}`. Defect: the field sent under another key.
  - In `Series.test.tsx`, beside the labels at :2998-3016: a `name` card with `placed` `{c: 0.95}` reads "Placed by its pages · 0.95"; one with `placed` `null` reads "Found by its name". Defects: the label read from `how` alone; C given to another precision.
- [ ] **Step 2: Run red** (`EV/task10b-red.log`): the library, serve and web tests named.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run green, then the workspace** (`EV/task10b-ws.log`) **and the web gate** (`scripts/check-all.sh`'s web half into `EV/task10b-web.log`; quote its `all green` line).
- [ ] **Step 5: Watch them fail against** each defect named in Step 1. Revert each.
- [ ] **Step 6: Commit:** "Say on the panel that a chapter was placed by its pages".

### Task 11: Docs (was 26; ~220 calls)

**Files:**
- Modify: `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`, `docs/status.md`, `docs/notes.md`.

- [ ] **Step 1: The design** (implementation PRs update it, as #398 and #407 did): §4 loses steps 3 and 4, step 4's placement-time score and tie rule, step 5's "it goes by its number only" and the paragraph "Steps 3 and 4 place by number ..." (:473-476), each replaced by ruling 1's words with its date; decision 3's tie, range-book and length rules go into step 1, and §3 says a placed chapter still takes part as a chapter (decision 12). §9 loses "by its number between two named chapters" and the number half of Split, gives ruling 6's report labels and ruling 7's panel label, and the retired `attach-chapters` bullet says 5c-1 did it. "Checks that prove it" drops "a chapter between two volumes sent to the one it scores lower against" and "a chapter range ... placed by its number", and says a number places nothing. "Left to the builder" drops step 4's score. Conflicts 1 says O765 made it moot. Delivery 5 names 5e-1, 5e-2 and 5e-3 as ruling 4 splits them, with Manga/Chapters, Manga/Extras and the Tachidesk directory out of the NAS library until 5e-3 merges.
- [ ] **Step 2: Rows** (five-part edits where a row closes, memory "Open items ritual"; the Rust test count by `scripts/status-test-count.mjs`; web counts measured with `vitest run --project node` and `--project jsdom`, not added up):
  - **O765**: closed by ruling 1 and this PR; the design's text and Task 3's `a_number_places_no_chapter` pin it.
  - **O767**: narrowed and left open: ruling 2's known limit (trim and crop: Frieren fan c029 against VIZ v04, RuriDragon's MangaPlus copies), with the real-material check's figures for Frieren and RuriDragon.
  - **O884**: narrowed and left open (ruling 5): the NAS's Bocchi files were renamed on 2026-12-13, and manga-test keeps the case; if it is built later, option C, the narrow fold, is the chosen approach (a chapter series no volume names takes the one volume series it matches without punctuation, in a library they share; never two volume series).
  - **O780**: the controller's measurement (below), or "not measured" with why; Manga/Chapters, Manga/Extras and the Tachidesk directory wait for 5e-3 in any case (ruling 4).
  - **O768**: decision 10 with the real-material check's reading; stays open for the repetition.
  - **O398**: widened (pre-flight 10): chapter pairs stored at their bar wait the same way where the pass stops before Task 8's derive; stays open.
  - **O340**: narrowed; chapter-in-volume pairs now apply, chapter-copy pairs wait for 5e-2, and the ruling on pack cuts remains.
  - **O766**: decision 9; stays open for 5e-3's Put in a volume.
  - **O779**: no edit: 5e-1 reads no `same_number` pair, and the row closes with 5e-2's copies.
  - **O875**: one sentence: the first derive after a deploy moves many chapters at once (decision 11).
  - **O885+** (claim pending): any limit the tasks, the real-material check or the live library's reading found.
  - Grep the bare O-numbers (O765, O766, O767, O768, O779, O780, O340, O398, O875, O884, O885+) across `docs/` and `web/src/`, and read every hit.
- [ ] **Step 3: notes.md section** "Content matching PR 5e-1: placement by pages (<date>)": Davey's rulings of 2026-12-13 (1 to 10), decisions 1 to 6 and 9 to 12 (decision 1's placement that drops with its pair, narrower than a volume join, and the question it leaves for 5e-3; decision 5's `brought` case, as a limit where Task 4 could not reach it), what each test pins, the defects each was watched failing against, the real-material check's prediction and result, the live library's reading and Davey's per-directory decisions (ruling 8), and in 5d's "What pack cuts B calls" (notes.md:39751-39763) `read_through`'s new `PageOrder` argument. What 5e-2 and 5e-3 carry, by ruling 4: 5e-2 directories following their placed chapters, copies of one chapter and ⇄; 5e-3 §9's Split with its caution (chapter_matches.rs:400-416), Put in a volume and whether hand placements ride in the library document, Undo, the report's by-hand and between-volumes counts, §6's items between volumes, and copies linking two series. No figure this PR did not measure.
- [ ] **Step 4: Commit:** "Record 5e-1 in the design, the status and the notes".

## After the tasks (the controller's)

1. **O780, before Task 3 or beside it** (it measures main's match pass, which 5e-1 does not touch). Material, chosen as 5b's was: from a read-only mount of the NAS's media share (`/mnt/daveynet/nfs/media 1` is read-write, so mount it read-only first; memory "NAS import 2026-11-16"), every chapter file of `Manga/Chapters`, `Manga/Extras` and the Tachidesk directory, and the volumes of the series they belong to, one volume of a series with many chapters held back in a directory under BIG; each directory added with `--library Manga`, matching on. The fingerprint pass reads every file first, so expect hours. Command: 5b's recipe (`.superpowers/sdd/content-chapters-5b-evidence/measure/report.txt`, line 1): `cargo build --release -p taiyaku-cli` on origin/main into BIG; `taiyaku library scan --add <dir> --library Manga --no-derive` per directory, then `taiyaku library scan`; `taiyaku serve --db <store> --addr 127.0.0.1:4471 --cache <store>/cache --insecure-cookies` with that directory's `feed.sh` and `rss.sh` beside it; after the startup pass, add the held-back volume's directory (a new volume makes its series' chapters due, design §3), then press Scan on it again with nothing new. Record the chapter pass's wall time and VmHWM for the startup pass and both re-checks, the `same_number` rows, and the 1-minute load. **The line:** a re-check whose chapter pass runs over 120 s on this machine at a load under 32 (about 10 minutes on the NAS, whose runner is 4-5 times slower), or a VmHWM over 1 GiB, means remembering the `same_number` scores under the floor ships before the owner adds Manga/Chapters and the Tachidesk directory to the NAS library, which waits for 5e-3 in any case (ruling 4). Under it, O780 narrows with the figures and stays open. Write EV/o780/report.txt.
2. Whole-branch review of BASE..HEAD, then a review of its fixes.
3. Mutation sweep on the branch diff under the flock (`flock /run/user/1000/taiyaku-mutants.lock` after `pgrep -x cargo-mutants`), the unviable count read; SIGKILL leftover timeout mutants by PID after.
4. **Real material.** A copy of `/home/davey/temp/manga-test` with 5a's Tachidesk copy, under BIG (hard links allowed; nothing may chmod or write through them; deleted when the check ends), its `Volumes`, `Raw`, `Chapters` and `Tachidesk` directories under one library with matching on, served by the branch's release build until the match pass and its derive end. Record the chapter derive's wall time and that of the pass's listing after it (pre-flight 10: no derive cost on the NAS is recorded, and the derive holds the library job lock). Then, once the pass idles, a second `taiyaku library scan` and a diff of every placement (work, key, member, spare) between the pass's derive and the scan's, which must be empty (decision 12, pre-flight 1). **The prediction comes first**, written from 5a's verdicts and manifests (`chapter_test/verdicts.json`, `held-out/report.txt` line 1 at the frozen bar) to EV/real/prediction.md, for 5e-1 alone: per series, which chapters go into which volume and how (a member edition under which key, or a spare of which copy), and what each entry keeps. 5e-1 has no directory follows, no copies and no ⇄: a directory's unplaced chapters stay in their own series' entry, every copy of a chapter number still shows in its entry, and no alignment is written between a volume and the chapters placed in it. It names where each of the 19 One Piece Cover Stories ranges lands, where Spy x Family's 18 Mangakakalot archives land (decision 10), and Frieren's and RuriDragon's (ruling 2). manga-test's Bocchi chapters stay apart from the volumes under O884 (ruling 5): their series `Bocchi the Rock` keeps its own entry beside `Bocchi the Rock!`'s volumes, and the prediction names any chapter whose pages place it in one of those volumes all the same. Then the run, and EV/real/report.md explains every difference before merge. Davey tries the scan report's rows and the panel's label on this server (§9, :673-675; Task 10).
5. **The live library (ruling 8), before merge.** Read-only, over ssh (`ssh -o BatchMode=yes root@192.168.1.69`; memory "Measuring on the deployment host"). Copy the live store's `library.db` and `-wal` to BIG as 5c-2's real-material check did (`/home/davey/.local/state/agents/taiyaku/content-chapters-5c2/evidence/real/live-copy.sh`: the source's device, inode, size, mtime and ctime the same before and after; a copy of `library.db` alone misses the WAL, notes.md:13911-13918), and query the copy, never the store in place. Read each library's `match_by_content`, and per library and directory the `chapter_match` rows of kind `volume` at C ≥ 0.9 with `chapter_slots` ≥ 8, marking which of them decision 1 reads (versions equal to the chapter's `chapter_lookup` mark) and decision 3 accepts (no more than `other_slots`; the volume file in a volume's group, under which key, shown or a spare). Then run the branch's no-walk `library derive` on a second copy in a sandbox with no directory reachable (5c-2's `live-derive.sh` beside it) and diff its placements against main's derive of a third. Report to Davey what 5e-1 would place, per directory: which chapters go into which volumes, as an edition of their own or as spares of the volume's copy hidden from readers, and what each entry keeps (pre-flight 4 names Ecchi's five chapter directories, One Piece's Cover Stories and Raw's Zelda pack from the listings). Davey decides per directory, for example by giving Ecchi's `Yuragi-sou no Yuuna-san - Colored` an edition key of its own, so it stays a separate edition a reader can switch to rather than a hidden spare; the changes are his to make, on the live library. Nothing is written to the live store; the copies are deleted once EV/live/report.md is written.
6. Claim check of the design edits, the rows, the notes and the PR body; each re-pass scoped to the correction commit and the PR body.
7. Final gate at a load under 32; quote the `all green` line.
