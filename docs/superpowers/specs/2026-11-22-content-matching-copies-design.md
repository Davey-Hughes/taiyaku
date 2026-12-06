# Content matching: copies

2026-11-22. The first of two PRs for item 4 of the parent design,
`2026-11-15-edition-matching-by-content-design.md`; pack cuts are the second,
a parallel lane (owner, 2026-11-22). It follows PR 3,
`2026-11-19-content-matching-volume-joins-design.md` (merged as b6d7cfe2).
PN is `.superpowers/sdd/content-volume-joins-evidence/real-material/`
`prediction-notes.md`, RM is `.superpowers/sdd/2026-11-22-content-pr4/`
`recon-material.md`; code paths are under `crates/taiyaku-library/src/`.
Owner rulings (do not re-ask) carry their dates where they apply. "My call
(told)" was put to the owner on 2026-11-22, who did not object; "my call" is
the controller's, told to the owner; "my call (new)" is made here (Calls for
the owner to check).

## Why

The owner's goal (2026-11-15) is to move `Manga/Raw` and `Manga/Chapters` off
Komga onto the NAS taiyaku, each series showing its English volumes with the
raw and fan editions beside them. PR 3 joins volumes by content at V ≥ 0.87,
with Split and Undo. But copies of one volume under one edition key are
stitched end to end into one long edition (`derive::place`; member order is
page order, `DeriveReport::merged`), and a ranged name (`v01-03`) is read as
volume 1 (`taiyaku-read/src/naming.rs:216-262`) and stitched on too. Only the
sole member of an edition takes part in matching (`matches::participants`,
`joins::seats`), so PR 3's real-material prediction had 82 of its 446 files
taking no part (PN:113-115).

## Goals

- Copies of one volume under one key show as one edition holding the best
  copy, with the others as spares an admin sees and picks from; or, where a
  library's admin turns it on, each copy is an edition (`raw`, `raw-2`, …).
- A ranged name is its own book, titled by its range, until the packs PR.
- Every volume left with one copy takes part in matching, and content finds
  copies that another spelling of the name put in another series.

**Non-goals:** readers switching between copies (owner, 2026-11-22); cutting
packs; Align suggestions (PR 3's follow-up); chapters (PR 5).

**Anti-goals:** a spare's page reaching a reader by any route; a pick a later
scan reverses or that depends on scan order; a change of shown copy that mints
a new work and orphans its readers' rows; copies read end to end.

## Constraints

- **Derive** (`derive.rs:1-30`) reads facts, rules and matches, and opens no
  file except to hash an entry once. The store has no page size: `scan_entry`
  holds `pages` and `size` (`schema/003_scanner.sql:12-25`), and a folder's
  `size` is the directory's own (`derive::Entry::size`).
- **Work identity.** A volume work is found by its (series, volume) address, a
  volume-less one by its hub's member paths (`derive::held_work`), and
  `content_key` hashes the hub's members (`identity.rs:12-19`).
- **Anchors.** A position or note keeps a slot and an anchor (digest, nth,
  page); where the page is gone, its slot answers (`state.rs:475-515`).
- **Libraries.** Works group whatever library holds them
  (`derive::grouped`); an account sees the members its libraries reach.
- V and the bar are PR 3's. Main deploys to the NAS on merge. Migration 034
  (main's 033 is the last); the packs branch renumbers after rebasing.
- **The O314 lane** (my call). Branch `o314-series-as-they-finish` (session
  first-scan-2) lifts `read_input` and `own_key` out of `grouped` and `place`
  (in `derive.rs`), a refactor with no change of behaviour; its early
  derive mode groups files by `place`'s key, so whichever PR merges second
  keeps `own_key` equal to `place`'s key.
- **The packs PR** (my call; `2026-11-22-content-matching-pack-cuts-design.md`,
  branch `content-packs`) cuts a pack before the pick, so its pieces arrive as
  ordinary files of their volume: the pick's input stays "the files of each
  (series, volume, key)". Only the shown copy joins, and `edition.joined_by`
  names its pair (`derive::joined_by` takes the first member's today).

## Approaches

- **A. Spares as editions flagged "spare".** Page routes serve them unchanged,
  but every place that lists editions (browse, ⇄, OPDS, download, search,
  progress) must skip them, and one missed site shows a spare to a reader.
- **B. Spares beside the edition. The owner chose B (2026-11-22).** The edition
  holds only the best copy; the others are a record of their own beside it.
  Nothing that lists editions changes, and a spare has no page address, so no
  route can serve it. The cost is a new table.

## Design

### 1. What a copy is

Derive groups entries by series, volume and key as today
(`derive::place`). Within one key of a group (my call, told) each entry
with no chapter number is a copy, and the entries with a chapter number are
together one copy, merged in name order as today. Of two or more copies, §3
picks the edition's member; the rest are spares.

- **Parts** (my call). A name marking a part (`part N`; the builder settles
  the spellings, such as `pt N` and `(N of M)`) is a piece of one volume,
  merged in order like a chapter, never a copy, since a wrong merge shows a
  long volume (as today) where a wrong copy hides pages. The O239 fixture
  (`test_support::router_over_an_edition_merged_from_two_libraries`) keeps
  working; the plan checks a NAS listing for multi-file volume spellings.
- **The same bytes twice under one root** (my call, new) are two members
  today, as a `member_root` row is per directory (`derive::write_roots`). They
  become a member and a spare wherever their names put them, the first in walk
  order naming the place, as across roots (`derive::place`); a file the store
  already holds for its key, as a member, a copy edition's member or the first
  spare row of its bytes in an edition, keeps the place over its bytes
  arriving later (`derive::keep_primaries`). That first row is the path the
  bytes were held at (`derive::spare_rows`), so a spare under several
  directories is shown again there whatever was picked, and however the
  copies switch was set, before. A directory's edition key changed and
  changed back can still move a primary or a spare to the place walk order
  names, since what is held is read under the key staged now; this is
  accepted, as it was for a primary before copies. Identical bytes are never
  editions of their own.
- A spare goes where its edition goes (joins, follows, Split); only the shown
  copy decides whether its directory follows (my call, new). Spares are not
  match participants (my call): the match pass reads members
  (`matches::participants`), and joins read editions. They are derive's output,
  rewritten each derive; the pick (§7) is an input.
- **A known limit** (my call, 2026-11-23). A rule that gives a directory of
  numbered parts one series name makes their same-numbered volumes copies,
  shown as spares (the JoJo case). No live store holds such a rule.

### 2. Ranged names (my call, told; owner, 2026-11-16: only these are cut)

The built-in volume rule (`RuleKind::BuiltinVolume`) reads a range: marker,
number, `-`, a larger number, optional suffix (`v01-03`, `v12-13s`,
`_v01-07A`). `v13A` stays 13; chapters are untouched; a rule that sets a
volume without a range clears it. A ranged entry is its own book in its
series, titled "Volumes 1–3" and listed after volume 1 (a series lists by
volume, then id: `browse::one_series`). Its address is its own, so it never
takes volume 1's work row; it follows its directory like a volume (the
target address is built in `joins::follow`); two with one range and key are
copies. It takes part in matching; against one volume its V is about a
third (PR 3 design, lines 116-118), so it matches only another copy of its
range.

**Titles and shapes** (my calls, 2026-12-02). A work is
  retitled whenever its derived range changes: it gains an end, its end or
  first volume moves, or its end goes, and then it is titled by its file. A
  hand title stands over the derived one, the slug is kept, and
  `title_derived` is written under a hand title too. A stored pair applies
  only between files of one shape: two single volumes, or two range books
  with the same first and last volume; a book numbered by hand counts as one
  volume. A file votes only among files of its own shape.

A rule that reads a range as its first volume, clearing its end as any rule
  that sets a volume without a range does, makes the range a copy of volume
  1, so §3's pages can hide v01 as the range's spare. That is by design; a
  rule giving the range its end is the remedy.

### 3. The best copy (my call, told)

From ruling 4's "larger pages, fewest missing", in this order:

1. The admin's pick (§7).
2. **Taller pages**, beyond a margin the builder sets (two scans of one source
   differ by a few pixels). Height, not area, so joined spreads do not win by
   width. A page's height is the height it is drawn at: a JPEG whose EXIF
   orientation turns it a quarter is as high as it is stored wide, as the
   reader, its tiles and its covers draw it (O679). It decides only when every
   copy has a height.
3. **Most pages**, for "fewest missing": the scan's page counts
   (`scan_entry.pages`), summed over a copy made of chapter files.
4. First in natural name order (`v01` before `v01b`).

The pick reads no content pairs (my call): no match pass or §5 setting
reorders a set's copies, though a stored pair can bring a copy into a set
(§4). Page height is a new fact, measured by the walk or by derive's hashing
exception (the builder's choice): stored per digest; present for every copy
before derive picks, so no pick flips late, but as below; taken with matching
off. A copy with a page file that does not open, or a read of its page or
archive the system fails, when measured is left unmeasured and measured
again at the next derive that wants its height.
Meanwhile its set is picked without heights, on pages and then name, so its
pick can change once the copy is measured; a copy with a page file that
never opens keeps its set so for good.
The early pass of a first scan (O314) never measures, and holds back any
  group whose copy set still lacks a height the pick needs; a set a pick
  decides may go early (main merge, ruling (c)). So on a first scan, copy
  sets appear at the job's end rather than as their series finish.

Awkward cases (RM §1, §3); the order stands and a pick is the remedy (my call,
new). Oshinoko v04 holds 377 pages, about two volumes (PN:181), and v04s 186.
Unless v04s is taller, step 3 shows v04; English v04 fits 185-191 of its slots
(RM, INFER section), so V is at most about half and raw v04 does not join.
Oshinoko v01 and v01b, 223 pages each, are refused by the solver at V 0; with
equal heights step 4 shows v01, and they stay copies, since only a rule parts
name copies. Kobayashi v08 (162 pages) beats v08b (82) at step 3 if heights tie.

### 4. Copies found by content (my call, told; narrowed by my call)

A stored pair makes two files copies when V ≥ 0.87, it is not split, they share
an edition key, the two files' series names agree once case, spaces and
punctuation are folded (`Kaguya-sama Zunousen`, `Kaguya-sama_Zunousen`), each
is the shown copy of an edition in a group with a volume, one library with
matching on reaches both, and they sit in different groups: the pair
`joins::applicable` drops today. Colour against black-and-white, and any
other pair whose names differ, stays apart, as PR 3 ruled for same-key
pairs (PR 3 design, lines 166-170). This runs after §1 and before
`joins::apply` (`derive::derive_in`).

- Which side moves follows PR 3's host order (official, fan, raw; older
  series; older work) and hand wins (owner, 2026-11-19). The mover's edition,
  spares included, joins the host's set and §3 picks over it. The panel marks
  it "matched by content · 0.97", with PR 3's Split and Undo.
- It counts in its directory's tally for "Directories follow" (PR 3 design
  §4), so a spelling's other volumes follow it (my call, new).
- Each copy of the set is a spare or an edition by §5's library rule: a
  library with matching off that reaches only the moved file keeps it as its
  own edition (my call).
- A file a join would bring under a key the host holds, with no stored pair to
  that key's file, stays out as PR 3 left it (`joins::Linking::link`).
- The mover's old work keeps its readers' rows, which come back with the file
  on a Split; they are not merged into the host's (my call, new).
- **A link belongs to the copy set** (owner, 2026-11-23, ruling A). A pick
  of any copy keeps the set's edition on the linked work and changes only
  the shown copy, with each copy an edition off or on.
- **Alignments** (my call, 2026-11-23). An edition's solver alignment comes
  only from a stored pair naming its shown file and the hub's shown file.
  Where a key's shown copy changed, its solver row is solved again only
  where this derive's joins want the two editions; otherwise it is dropped
  and counted (`dropped_alignments`). So a set showing chapter files joins
  through its one-file spare, and a set stays linked after a taller copy
  replaces the paired one. A person's alignment is never dropped (O717).
- Rejected (my call): §4 as first written, with no name test, hiding one of
  each colour/black-and-white pair (38 of O340's 52 above the bar, PR 3 design,
  lines 86-88).
- Rejected (my call): folding series names when grouping, a wider change that
  merges series rows and slugs in every library.

### 5. Each copy its own edition (owner, 2026-11-15)

- A per-library switch, off by default, built as `match_by_content` is
  (`schema/028_fingerprints.sql:4`, `libraries::set_match_by_content`,
  `libraries_api::LibraryChange`). Changing it runs a derive, then kicks the
  fingerprint pass, whose idle end starts the match pass, as a scan's end
  does, so the copies it makes editions are looked up without a Scan.
- On, the best keeps the directory's key and the others take `key-2`,
  `key-3`, … in pick order. Keys are sticky
  (my call, 2026-11-23): a copy whose stored edition already gives it
  `<key>-N` keeps that key unless it becomes the shown copy, and only copies
  with no stored key take the lowest free N from 2, skipping the group's
  keys, the keys other copies keep and every stored key whose edition holds
  none of the set's files. Each is an edition
  like any other and takes part in matching; their pair writes an alignment as
  PR 3's "Already together" does. The pick reads no pairs (§3).
- **Libraries.** A copy is a spare only when every library that reaches it
  also reaches the best copy (my call) and has the setting off (my call, new);
  otherwise it is its own edition, keyed as above, so no account loses a
  volume its library holds. Nested (Manga at `/Manga`, Kids at `/Manga/Kids`):
  with the best in `/Manga/Foo`, the copy in `/Manga/Kids/Foo` is `raw-2`, as
  Kids reaches it and not the best; with the best in Kids, the `/Manga/Foo`
  copy is a spare, as only Manga reaches it. Chapter files split across
  libraries still merge and are narrowed.
  A route that changes which libraries hold a directory derives, and reads
  every work into the registry again, before it answers, so a page read once
  it has answered is served by this rule (my call, 2026-12-02): moving a
  directory, Remove from this library, adding a directory another library
  holds or making a library with one, and removing a library that takes or
  unlinks a directory. Each then
  kicks the fingerprint pass, as changing the switch does, and so does
  removing a directory: the fingerprint pass reads a file the route brings
  into a library with matching on, and the match pass it starts as it goes
  idle looks up each file whose set changed, without a Scan. A rehearsal
  writes nothing and starts no pass.
- Off again, the editions become spares and their readers' rows wait on their
  keys. A pick swaps the keys of the picked copy and the copy shown before it,
  where that copy stays an edition of its own;
  a position on a file that changed key keeps its slot.
- **A rule and the switch.** With each copy an edition, an edition no derive
  wrote that holds a file shown as a copy beside its set's best is retired,
  as the spare that file is with the switch off retires it; and a copy's
  edition no derive wrote is retired once each of its files is a member the
  derive wrote elsewhere, as a rule taking the copy out of its set leaves
  it. Its readers' rows wait on its work and key (my call, 2026-12-02). So a
  rule and the switch end the same works, members and spares in either
  order; with three or more copies the keys can differ, as a copy after the
  one a rule takes out keeps its key where the switch came first. A rule
  that renames a set's key with each copy an edition retires the old copy
  edition (`<old>-2`) and leaves the old `<old>` standing, as a renamed key
  leaves it with the switch off.
- **Lookup** (my calls, 2026-12-02). Beside its three leaders
  by votes, a lookup scores the other copies of its set, the files a stored
  pair links to those copies, and the other copies of each file it scores,
  within libraries and shape. Once a pass's lookups end, it closes each copy
  set it looked a file of up: each copy taking part is scored against every
  file a pair links to any copy of the set, and every other copy of each
  such file, where no pair is stored. A pair between a copy and a file whose
  votes went elsewhere at its lookup is O392's. A file's mark records what
  its lookup read beside its prints: the other copies of its set taking part
  and, for a range book, its first and last volume. A listing looks a file
  up again where either now differs, as a rule, a hand value, a rename, the
  copies switch or the pass's own derive can make it, so a file whose set or
  shape changes is looked up again. The pass lists again after its own
  derive, which can join two copies into one set (§4), and ends once a
  listing finds nothing due, so its pairs wait on no later press.

### 6. Positions, notes and the work (my call, new)

- `held_work` probes a group's spares' paths as well as its members', so a
  volume-less work whose shown copy changes is found again, not minted anew.
- Anchors are never rewritten. A position whose anchor names a spare of its
  edition, or a member or spare of an edition that is a copy of it
  (`copy_of`), opens the page of the shown copy numbered as its page is in
  the whole copy it names, clamped, in a read and in a fold's plan (my call,
  2026-12-02, so a place stays on its row's own edition when the switch
  makes its file `ja-2`). In a copy of several files, chapters or parts,
  that is its page in its file after the pages of the copy's files before
  it, in page order: each spare row keeps those pages (`spare.pages_before`),
  and a copy edition's member counts them from its members before it. That covers
  a pick, a better copy and the first derive after upgrade, where a reader in
  the second of two stitched copies would otherwise land on the last page
  (`state::resolve_position`). An undone pick sends the anchor back to its
  file.
- A note on a spare's page is stale at its slot, as a note never moves to a
  page it was not written on. A position on a pack's pages falls back to its
  slot.

### 7. The admin's pick (owner, 2026-11-22: stored as a Split is)

A row names the picked file's digest, with who and when; it wins step 1 of §3,
and of two picks in one set the later wins. The panel shows each copy set as
one radio group, Automatic, naming the copy it picks, then each copy (the
owner, trying the prototype). Choosing a copy writes its row and deletes picks on the set's
other copies; choosing Automatic deletes it; each is applied at once and runs
a derive. A pick of a copy of a linked set keeps the set's edition on the
linked work (§4). Derive never deletes a pick; it stops applying if
the file's bytes change. Both routes are admin-only, declared in the three
route tables (`routes::guarded_routes`, `grant_postures` and
`narrowing_postures`).

### 8. What an admin sees

The Series page's volume panel (`MatchMarks` in `web/src/VolumePanel.tsx`)
lists, below the "matched by content" marks, an edition's copies, and a set's
copies each made an edition of its own, as §7's radio groups. Each copy's row
shows its first page as a thumbnail, its path, pages and page height, and how
it was found (by its name, by content with its own pair's score, in with its
set, or the shown copy's bytes again, which offers no choice of its own); an
edition's copies also say which is shown and why. A Split stays on a linked
edition's mark, one per edition; no copy's row has one. The Library page gets
the setting. Readers see nothing new (`browse::EditionCard`). A copy's
thumbnail is read through an admin route of its own,
`GET /api/library/copies/{sha256}/thumb`. The owner decides UI by trying it:
the plan carries a prototype task before tests. The scan report's "Merged"
(`web/src/ScanReport.tsx`, doc at `DeriveReport::merged`) now counts only
chapter files joining a page sequence.
New counts: spares, copies made editions, ranged names, retired editions,
editions left standing that hold a spare (`unretired_editions`), and page flags
and alignments dropped (`dropped_page_flags`, `dropped_alignments`).

### 9. Effects on joins, O401 and O402

- Raw `[Oshi no Ko]` v1, v3, v4, v12 and v13, which took no part (PN:156-158),
  hold one shown copy each and take part (RM §3), joining only where the pick
  (v4, §3) and a partner allow. Not v6 (my call): it held only the two `v06-07`
  packs, now a range book (§2) and its spare, so v6 does not start taking part.
- **O401** (`docs/status.md`): after §1 no scan writes two members with
  one digest, so it closes for scanned files. A `taiyaku.json` may list one
  archive twice (`schema/021_anchors.sql:1-4`); if that reaches
  `participants`, the row narrows to it.
- **O402** (`docs/status.md`): unchanged; §4 reuses the host order it names.
- **Upgrade** (my calls, 2026-12-02). The copies migration
  records a derive owed wherever a work is stored, and the match pass lists
  nothing until a derive that reaches its end pays it. A route whose derive
  pays it starts the pass, as the scan job's end does; a start that scans no
  directory leaves matching waiting for the next derive. The upgrade forgets
  every lookup mark and keeps every pair, so the first pass looks each file
  up again by its shape.

## Left to the builder

- The shapes of the spare record, the pick, the range and page height; how
  the copy step sits between `place` and `joins::apply`; how spares travel
  through joins and follows; how the API carries copies to the panel.
- A copy under a paused root or whose file is gone, and an alignment past a
  shrunk edition's end: as derive treats members today (O716, O717).

## Checks that prove it

1. **Derive tests** for each rule in §1-§7, on fixtures where right and wrong
   differ, each failing with its defect hand-applied (stitching restored, a
   spare served, a pick reversed by a rescan). Derive twice writes nothing the
   second time; the rule-editor preview shows copies without keeping them.
2. **No route serves a spare.** As a reader, every page, thumb, cover, OPDS,
   download, progress and notes route over an edition with spares returns only
   the shown copy's bytes.
3. **Upgrade.** A store built by main 42b68c29 with stitched editions gets a
   position and a note on page N of a second copy. On the branch every work
   keeps its id, the position opens page N of the shown copy, the note is stale.
4. **The parser**, run over every name in the test library and a NAS listing,
   lists each name whose volume changes or that reads as a part; each is a
   range or a part.
5. **Real material.** A copy of `/home/davey/temp/manga-test` with PR 3's
   labels and fan rule, served and scanned. A prediction written before the
   run covers every copy set (the shown copy and why), ranged name, volume
   newly taking part (joins or not, V where measured) and content copy, by
   name for §3's cases, Kaguya `_v01_DC`, the `v06-07` packs, Zelda v1-v9
   (PN:177-180) and the English colour directories. Every difference is
   explained before merge. A pick survives a rescan, Undo restores the
   automatic pick, the setting gives `raw-2` with ⇄ and back.
6. The usual gates, whole-branch review and mutation sweep.

## Calls for the owner to check

1. §1: identical bytes under one root are a member and a spare.
2. §1: a spare follows its edition; only the shown copy decides a follow.
3. §3: the awkward picks stand on the order; a pick is the remedy.
4. §4: a content copy counts in its directory's tally for following.
5. §4: the mover's old work keeps its readers' rows.
6. §5: a copy is an edition where any library reaching it has the setting on.
7. §6 whole: spares' paths, positions on a spare, notes on a spare's page.
