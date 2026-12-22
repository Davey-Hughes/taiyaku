# Content matching: pack cuts

2026-11-22, approved by the owner that day; refreshed 2026-12-20 against
main `3f3d50a81`, on whose lines every citation stands. The second of the
two PRs that deliver item 4 of
`2026-11-15-edition-matching-by-content-design.md` (the parent design); the
first is `2026-11-22-content-matching-copies-design.md` (the copies design),
merged as #364. Both build on PR 3
(`2026-11-19-content-matching-volume-joins-design.md`, merged as #280).
The work is two PRs (Lanes): part B closes O340, and part A rewrites its
row. O937 records what it leaves for chapters (§5); any other row it opens
is written O-NEW-1, O-NEW-2 and so on until it is numbered. Owner rulings
carry their dates. "My call, told" was put to the owner on 2026-11-22, who
did not object; "my call" is the controller's, told to the owner; "my call,
new" is made here (Calls the owner approved). Where main had moved under an
approved decision, the refresh put the point to the owner, who ruled on
2026-12-20 (Owner's calls, 2026-12-20).

## Why

The owner's goal (2026-11-15) is to move `Manga/Raw` and `Manga/Chapters` off
Komga onto the NAS taiyaku, each series showing its English volumes with the
raw and alt editions beside them. Much of `Raw` comes as range packs: a
directory named `Oshinoko v01-03` holds three volumes. Before the copies PR
the name parser took only the first number after the marker, so a pack was
filed as volume 1 and stitched end to end onto volume 1's other files. In
PR 3's real-material prediction, 41 of the 82 files of 446 taking no part
were range packs (`.superpowers/sdd/content-volume-joins-evidence/real-material/prediction-notes.md:113-116`).

The copies PR stopped the stitching. The builtin-volume rule now reads the
range as well (`volume_range_marked`, `naming.rs:336-350`;
`rules.rs:623-633`), stored as `work.volume_end` (`034_copies.sql:57`),
and a range keeps a group of its own (`derive.rs:1862-1869`): the pack is
its own book, titled "Volumes 1–3" (`derive.rs:6027-6030`) and listed after
volume 1 (`docs/guide/libraries.md:72-73`), readable but with its volumes
outside their works. This PR cuts it into the volumes it holds, each piece a
file of its volume.

## Goals

- A file whose name carries a range is cut into one piece per volume, with no
  admin action, when content finds each volume of the range in a stretch of
  its own and each piece can be filed (§5).
- A piece reads, pages, covers, downloads and syncs like any other member,
  and no byte is written into the owner's library.
- An admin can Split a cut; the pack is then one book, a later scan keeps it
  so, and Undo cuts it again.
- A position or note on a pack keeps its page through a cut and an un-cut,
  and no reader's progress row is deleted.

**Non-goals:** linking an omnibus (one volume number over several volumes'
pages) to the volumes it covers, which stays whole (owner, 2026-11-16; O339);
placing chapters into a piece, since 5e's placement places none into a range
book (§5; O937, owner, 2026-12-20); readers switching between copies (owner,
2026-11-22).

**Anti-goals:** **a piece filed as the wrong volume**, or as a copy of a file
it is not (colour against black-and-white), where a pack left whole is
acceptable; a Split that a later scan reverses, or a cut that loses a
reader's place; one cache key naming two different images.

## Constraints

- **C is exactly PR 1's**: (long_paired / |A|) x (long_paired / span_B), A the
  volume, B the pack, long runs of at least `LONG_RUN` = 4 slots
  (`match_experiment/features.rs:31-61`, `volume_match.rs:24`). The server
  has computed it for every pair since 5b (#367; `volume_match::score`,
  `volume_match.rs:148-188`; `containment_score`, `:194`), with `span_b`
  (`:121-135`), but stores only V for a pair of volumes (`matches.rs:441-444`).
  The bar is `bars.json`'s `pack`, 0.49565584854631506 (`notes.md:28145`),
  which print fix PR 1 kept under C′, the print that shipped
  (`print_test/bars.json`; notes.md, "Print fix PR 1: the measurement
  (2026-12-09)", "Each line under each print"); a stretch at the bar counts.
- **Prints and versions.** Stored prints are C′, `fingerprint::VERSION` 2
  (`fingerprint.rs:26`), scored under `SCORER_VERSION` 2
  (`volume_match.rs:28`); O857 (#406) bounded `tight_strip_runs`
  (`fingerprint.rs:306`, the server's) under the same version. A pair
  counts as scored only under its own versions (`043_match_versions.sql`),
  so a pack's pairs carry them as a volume's do.
- **That bar says a volume is inside a pack, not where its edges are, and no
  pack this PR can cut was held out.** PR 1's four held-out packs
  (`notes.md:27770`) were Zelda's four directories, which the server reads
  as separate files (§1; `match_experiment/manifest.json`), so its 18 of 18
  (`notes.md:28320`) measured nothing this PR cuts. Every cuttable pack was
  in PR 1's dev, so its pairs' runs and `span_b` sit in PR 1's dev scores.
  No seam was measured; hence Checks 4.
- Derive reads two inputs, and the admin's picks, which decide no structure,
  and opens no file (`derive.rs:4-25`); the rule preview runs it in a
  transaction it rolls back (`derive.rs:770-775`).
- **No reader's row is overwritten or deleted when it follows a page.** 5d's
  move lands a position or note by its anchor, and one that cannot land
  waits where it is (`follow.rs:1-10`; §7).
- **A piece changes the sidecar format.** `docs/sidecar.md:534` keeps version
  bumps for changes that make an old reader wrong, and a reader that ignored
  a member's first page would read the whole pack.
- Main deploys to the NAS on merge.

## Approaches

How a member stands for part of a file (owner picked A, 2026-11-22):

- **A. A file plus the pages it covers. CHOSEN.** The member gains a first
  page and its page count becomes the piece's; page lookup adds the offset,
  so the page and tile caches (`cover.rs:212`, `:292`) key on the file's page.
- **B. A made-up file id per piece.** Rejected: an indirection everywhere.
- **C. Pieces written out as new files.** Rejected: writes into the library.

Whether cuts apply by themselves (O340; owner, 2026-11-22):

- **A. Automatic, with Split to undo. CHOSEN.** A pack is cut only where every
  volume of its range lands in its own stretch; otherwise it stays whole, as
  the copies PR leaves it. Cuts go live only once the held-out test passes.
- **B. Suggestions only.** Rejected: the Proposals screen cannot show them
  until the Align-suggestions PR, so every pack would stay whole until then.

## Design

### 1. Which files are packs

A file whose name carries a range, by the copies PR's parser
(`volume_range_marked`): a work with a `volume_end`. A directory of image
subdirectories is one member, its pages every image under it in whole-path
natural order (`docs/sidecar.md:307`). A directory of archives is no pack:
each cbz in Zelda's `v06-07/` is a member of its own
(`prediction-notes.md:177-180`). A name with one number stays whole whatever
it holds (raw `Oshinoko v04`, 377 pages, about two volumes,
`prediction-notes.md:181`). A pack held by hand is not cut (my call, new,
from the 2026-11-19 ruling: a cut moves its pages into other works); a hand
volume already ends the range on main (`end_after`, `derive.rs:3735`).

### 2. A member that is part of a file

- **Store.** `member` (`001_initial.sql:52-63`) and the sidecar's `Member`
  (`sidecar.rs:200-207`) gain the first page, 0 for a whole file; `pages`
  is the count the member covers.
- **One page address** (my call, new). Every stored or keyed number naming a
  page of a file counts from the file's page 0: cache keys, anchors
  (`MemberPage`, `sidecar.rs:355-363`; `021_anchors.sql`) and match runs.
  `Edition::locate` (`sidecar.rs:253`), the anchor maps `member_page` and
  `slot_of` (`:287-347`), and `EditionView::locate` (`view.rs:416`)
  return the page within the file; pages, tiles and OPDS (`routes.rs:976`,
  `:1318`; `opds.rs:796`, `:922`) then need nothing more. Code that counts
  a member's pages from 0 for itself takes the first page too: 5d's
  `follow::PageOrder::of` (`follow.rs:430-451`), `state.rs:1082`,
  `fold.rs:458` and the core's `credits.rs:160`.
- **Clients build anchors too.** The web reader asks the core through wasm
  (`web/src/resolver.ts:191`; `crates/taiyaku-wasm/src/binding.rs:198`), so
  it follows the core. The iOS app has its own `memberPage`
  (`TaiyakuDTOs.swift:442`, `PositionSaves.swift:403`), and a build that
  does not know a member's first page would save a place on the wrong page
  of the pack. So a document holding a piece is sidecar `VERSION` 2
  (`sidecar.rs:505`, 1 today; owner, 2026-12-20): a reader that refuses a
  newer version (`sidecar.rs:507`) refuses the piece rather than misplace a
  reader. The iOS change rides in part B, whose plan first confirms that the
  iOS app refuses a newer version.
- **Covers and page 0.** The cover cache (`cover.rs:190`, digest and render
  tag), `page_zero_member` (`browse.rs:862-880`) and `cover_address`
  (`library_api.rs:218`, page 0) key on the digest alone; each takes the
  first page, or every piece shows the first piece's cover.
- **Identity.** `content_key` hashes the hub's member digests
  (`identity.rs:24-49`) and is UNIQUE (`001_initial.sql:30`). A piece adds its
  first page and count; a whole member hashes as today, so no key moves.
- **Download.** A one-file edition is sent byte for byte (`download.rs:192`).
  A piece never is, `advertised_type` (`:294`) says so, and the generated CBZ
  holds its pages only: its slice of `taiyaku_read::member_page_entries`
  (`pages.rs:1318`), which `download.rs:762-766` lists whole today.
- **Never.** A piece is not stamped (`stamp.rs` would write one volume's
  metadata into the pack; its `plan` query, `stamp.rs:80-91` in the
  library crate, is where a piece is left out), and takes no part in PR 3's
  volume pass, which would read the whole pack's prints as one volume
  (`matches.rs:196`).
- **One digest, several pieces.** Derive tells files apart by digest in
  `place`'s byte copies (`derive.rs:3079-3115`), in `copy_sets::by_content`
  and `joins::seats`, which leave out bytes held in two places
  (`copy_sets.rs:412-413`), and in placement's volume files
  (`derive/placement.rs:1384-1390`). A piece is named by its digest and first
  page in each.

### 3. Looking a pack up (my calls, new)

- **Out of the volume lookup, as main has it.** Since the copies PR the pass
  offers a range book only files of its own shape, ranges of one first and
  last volume (`volume_match::same_shape`, `volume_match.rs:280-289`), so a
  pack takes no votes from a volume's true partner, and two copies of one
  range are scored against each other as copies. Files already looked up
  stay as they are (`matches::looked_up`, `matches.rs:258`).
- **Its own lookup.** A pack's slots vote over the single-volume files as
  PR 3's do, keeping `LEADERS` (3, `volume_match.rs:203`) leaders per volume
  of its range, not 3 in all (O392). Other packs stay out: pack against pack
  is in no rule (`notes.md:27899`).
- **Scored with C** by the server's `score`, each side in its own work's
  reading direction, where one library with matching on reaches both (PR 3
  §1); each pair is stored with its C and stretch (§5).
- **Again later.** A pack kept whole for want of a stretch is looked up again
  by the next pass that indexes new files, and under a new print or scorer
  version, as `match_lookup`'s marks already do for volumes; they carry a
  file's range since the copies PR (`034_copies.sql:74-76`).

### 4. The seam finder

A pure function over stored fingerprints: the pack's and its candidates'
slots in, a cut or "whole, because" out. `volume_match::page_runs`
(`volume_match.rs:333`) and the chapter scorer `chapter_match::score_chapter`
(#504, `chapter_match.rs:80-137`), which finds one chapter's stretch inside a
volume, are the nearest code; nothing cuts a file into volumes today.

- A candidate at or above the bar gives a stretch: span_B, from its first
  long run's start to its last long run's end, in pages of the pack.
- A volume may have several stretches, each a copy (my call, told: Kaguya
  `v05-08` holds v08 twice): the finder looks again in unclaimed pages until
  nothing clears the bar, merging one volume's overlapping stretches.
- **Each copy scored alone** (changed in the dev phase, 2026-12-20, before
  the freeze). `solve` aligns the whole of both sides, so a candidate the
  pack holds twice scores the same split across both copies as paired with
  one, and float rounding picks a split: the look's long runs straddle the
  copies, C falls (0.36 for v8, 30 pages, v8), and looking before and after
  them finds neither copy. So where a look's paired runs, long or not, fall
  in more than one copy, the candidate is scored again against each copy's
  window. A run opens a new copy where its implied start (its first pack slot
  less its first candidate slot) lies at least half the candidate's slots
  after that of the copy's first run. Counted from the run before it instead,
  pages paired by chance between two copies join them in steps each under
  half, as they did on the dev packs (Kaguya `v21-22`). A copy's window goes
  from its first run's implied start to its last run's plus the candidate's
  slots, within the segment. The copy with more of the look's pairs than any
  other is always scored, whatever its share: it is the best evidence of
  where the candidate lies. Any other is scored from a quarter of the pairs.
  Of a volume printed n times some copy holds at least one in n of them, so a
  quarter reaches a volume printed four times over where its copies tie, and
  a whole copy beside a part printed again that holds up to three quarters of
  the pairs. Copies under that are left out, since against a window as short as
  a volume `solve` can pair an unrelated one well enough to clear the bar, and
  each window scored is another chance of it. A window under half the
  candidate's slots, cut short by the segment's edge or by pages the pack
  lacks, is left out too, since C would measure that window and not the
  volume. Of the copies scored, the window of highest C is taken, the earlier
  on a tie; with none to score, the look stands whole. Short runs count
  because `solve` can leave one copy only a page or two, its cover among them.
  The pages before and after that copy's long runs are looked at again, each
  only where they hold at least the candidate's slots.
- **A part of a volume printed again** beside a whole copy gives no stretch:
  its window holds less of the volume and scores below the whole copy's, and
  the pages left beside the whole copy are fewer than the volume's, which a
  re-look does not score.
- **The cut stands only if** each number of the range has a stretch, no two
  numbers' stretches overlap, and no stretch has a number outside the range
  (my call, new). Otherwise the pack stays whole, with the reason. So a pack
  with a spread volume that does not align (Oshi no Ko `v04-05`) stays whole
  (my call, told; the held-out Kobayashi packs are left out of every example).
- **A volume the library lacks** gives no stretch, so its pack stays whole (my
  call, new); in the test library each has an English file (`ls Volumes/`).
- **Seams.** Pages in no volume stay with a piece next to them (my call,
  told). Which one (my call, new): seams sit at each stretch's start, so
  pages before the first stretch go with the first piece and a gap with the
  piece before it. Each piece then opens, and takes its cover, on a page that
  aligned with its volume.
- **Builder's option: subdirectories.** A seam may move back to a
  subdirectory boundary inside the gap before its stretch. A boundary never
  makes a seam alone: `Oshinoko v01-03` lists its v03 first, and some
  subdirectories are second scans. Every test pack is an image directory,
  none an archive (`find` over `Raw/`), so the content-only path is proven
  on fixtures.

### 5. What derive does with a cut

- Derive cuts a pack when its stored pairs give a cut, the held-out test has
  passed (Checks 4), and the pack is neither held by hand nor split (§6).
- **Before the pick** (my call). The cut runs after `grouped`
  (`derive.rs:930-935`), whose byte copies are found by digest, and before
  the copies design's best-copy pick (`copy_sets::pick`, `:947-951`), which
  runs before `joins::apply` (`:952`) and 5e's `placement::place_chapters`
  (`:955-959`), so each piece arrives as an ordinary file of its volume (the
  pack's series and key, its stretch's number) for the pick, spares and
  "each copy its own edition" (owner, 2026-11-15, ruling 4;
  `library.each_copy_an_edition`). Pack pairs are stored in `content_match`
  with the pack side's stretch, so `edition.joined_by`
  (`030_content_matches.sql:46`) can name a piece's pair.
- **Filing follows the copies design's gate** (my call; its §4). A piece
  joins its volume's work (its stretch's partner's; with several, the one it
  scored highest against, then PR 3's host order) as an edition where that
  work holds no edition with the piece's key (PR 3's join rules). Where it
  holds the key, the piece becomes a copy only when the two files' series
  names agree once case, spaces and punctuation are folded
  (`copy_sets::folded`, `copy_sets.rs:360-368`). Otherwise the
  piece cannot be filed and the whole pack stays whole, saying why (§8).
- **The case it protects: Kaguya's colour packs**
  (`Kaguya-sama_Zunousen_color_v01-03`; `Kaguya-sama Zunousen color` v01-06,
  v01-10, v04-06, v07-19, v11-19). Past v03 their partners are black-and-white,
  in works holding the black-and-white raw under `raw`, and their series name
  folds apart from `Kaguya-sama Zunousen`, so neither hides the other.
  Predicted: the five holding a volume past 3 stay whole; `_color_v01-03` is
  cut only if its pieces score highest against English Full Color v01 to v03,
  whose works hold no `raw` (`prediction-notes.md:83-89`).
- **One cut for every library** (my call, new): works are grouped regardless
  of library (`derive.rs:1723-1726`; only a chapter entry is grouped by its
  libraries, O837, and a piece is never one), and a cut is a fact about a
  file.
- **Chapters and pieces** (owner, 2026-12-20; O937). 5b's lookup scores a
  chapter against volume files of any shape, packs included
  (`chapter_match.rs:174-180`), but
  5e's placement places no chapter into a range book (`volume_files`,
  `derive/placement.rs:1384-1390`) and reads one as no single volume between
  volumes (`split_between_volumes`, `:1000-1008`); O902 counts the chapters
  that stay in their entry for that. A piece arrives before placement as a
  single volume, so placement would take it for a target unless told not to.
  A piece is no placement target in this work, and stands between volumes as
  the range book did, so chapters paired with a cut pack stay where they
  stand today. O937 records placing them by the piece that holds their
  pages, O902's chapters among them.
- **The kept work is never folded.** While a pack is cut its uncut book's
  work stands with no group of its own. Derive's only `DELETE FROM work` is
  the fold of a superseded work (`derive.rs:1108-1124`; `superseded`,
  `:4403-4489`; `fold::absorb`, `fold.rs:1988`), whose position move keeps
  the newer row. `superseded` passes a cut pack's work over today only
  because two or more works hold its bytes (its fifth condition,
  `derive.rs:4417-4419`); derive leaves the work out by rule instead.
- The scan report counts packs cut and kept whole, beside `ranged`
  (`ScanReport.tsx:546-561`; `DeriveReport::ranged`, `derive.rs:638`).

### 6. Split and Undo

- **Split** is an admin action on any piece and splits the whole cut (my
  call, new: a pack short of a piece breaks the every-volume rule). It
  records who and when against the pack's digest and runs a derive at once.
- **Undo** clears the record and runs a derive; stored pairs re-cut the pack.
- A rename keeps a Split; a pack whose bytes change is a new file, as with
  PR 3's pairs.
- Admin-only routes in `guarded_routes`, `grant_postures` and
  `narrowing_postures` (`routes.rs:2872`, `:3306`, `:3922`), on the model
  of PR 3's `split_match` and `undo_split` (`curation.rs:740`, `:794`),
  which derive at once. The record is read on every derive, as a content
  match's Split (`030_content_matches.sql:21-36`) and an admin's pick
  (`derive.rs:17-20`) are.

### 7. Reading positions and notes (my call; as the copies design's §6)

5d built the move this section needs (O801, #414). `follow::follow`
(`follow.rs:109`) lands each position and note by its anchor on the edition
holding its page, never overwrites, re-keys or deletes a row, and leaves one
that cannot land waiting where it is, counted (`follow.rs:1-10`, `:357-383`;
`DeriveReport::waiting_rows`, `derive.rs:474`). A cut moves the rows, as
`How::Move` does, and `How::Copy`, written for this cut and still without a
caller (`follow.rs:3-4`, `:44-54`), goes (owner, 2026-12-20).
`read_through` judges a piece read by page, not by file (`:382-405`); and
`mark_read` (`:493`) writes over no held row. Derive drives it for chapters
only (`derive/reading.rs:19-28`, `:213`, `:256`), so this PR adds a driver
for packs.

- No progress row is ever deleted by a cut or an un-cut. While a pack is cut
  its uncut book's work is kept, and a row that cannot land on a piece waits
  there; any un-cut (a Split, a volume's file gone, its directory paused,
  matching switched off, the pack held by hand, a seam that moves) moves the
  pieces' rows back onto it.
- On a cut, volumes a reader read through inside the pack (pieces wholly
  before their position) are marked read; the position itself goes to the
  piece that holds it. Where the reader already has a row on the target,
  both rows are kept: main settles what this design left to the builder, as
  the held row stands and the arriving one waits, so none is lost. The rows
  move onto the pieces on a cut and back on a Split (owner, 2026-12-20), so
  one live row stands for each place, and a reader who read on in a piece
  keeps that place when the pack goes back to one book.
- Anchors are never rewritten: under one page address (§2) an anchor on the
  pack names a page of the piece that holds it.
- Notes do as positions (my call, new): each moves to the piece holding its
  page, and back with the positions on an un-cut.

### 8. What an admin sees

- On a piece, wherever the copies design lists a copy: "cut from `<pack>`",
  its pages and C, and Split pack, confirmed as "the whole pack goes back as
  one book".
- On a pack kept whole: why (a volume with no stretch and its best C, an
  overlap, a stretch outside the range, a piece that cannot be filed, with
  its work, the file holding its key and both series names, held by hand,
  split), with Undo where split (my call, new).
- Prototyped on a live server for the owner to try before tests are written.

## Lanes (2026-12-20)

The lanes around the copies PR are moot: copies, 5d and 5e have merged. The
work runs in two parts, in this order, each its own PR (owner, 2026-12-20):
part A's PR merges whatever the held-out result, so its record is on main
before any cut is wired, and part B's merges only on a pass.

**Part A: the lookup, the seam finder and the held-out run.** Nothing the
server runs changes, and no migration is needed.

1. The pack lookup (§3) and the seam finder (§4) as pure functions beside
   `volume_match`'s, over its slots and `score`; Checks 1.
2. The finder developed on Kaguya's and Oshi no Ko's packs only, over a
   scanned copy's stored fingerprints read by a `taiyaku-cli` harness in the
   way of `match_experiment` (Checks 3).
3. The Kobayashi prediction and pass criterion committed, then the one
   held-out run, with no change after (Checks 4), and its result in
   `docs/notes.md`. A fail ends the lane: packs stay whole and the result
   goes to the owner.

**Part B: the cut, only after part A passes.** Its migration takes the next
free migration number when part B starts.

4. The part-of-file member end to end (§2), proven on fixtures that put a
   piece in the store directly; Checks 2.
5. The pass looks packs up and stores their pairs, with C and stretch (§3).
6. Derive cuts packs and files the pieces (§5), moving positions and notes
   with 5d's `follow` (§7).
7. Split and Undo (§6) and what an admin sees (§8).
8. The scan report; `docs/notes.md`, `docs/status.md` (O340's row and
   O937's), `docs/sidecar.md` and `docs/guide/libraries.md:72-73`;
   Checks 5 to 7.

## Checks that prove it

1. **C is PR 1's.** For each pack-line pair in print fix PR 1's C′
   re-score of dev
   (`.superpowers/sdd/2026-12-06-o776-print-fix/evidence/dev/c2/scores.tsv`)
   whose pack the server reads as one member, leaving out Kobayashi's seven
   packs (Checks 4), the server's C equals the file's `score` to six
   decimals (local evidence; CI gets fixtures). It reads C only, never a
   stretch. PR 1's own `scores.tsv` was printed under version 1, which the
   server no longer prints.
2. **The piece.** On fixtures with a directory pack and an archive pack cut in
   the store: the page and tile routes answer a piece's page N with the
   file's page first + N; two pieces get two covers and two `content_key`s;
   a piece downloads as a CBZ of exactly its pages with an exact
   `Content-Length`; OPDS agrees; a position the web reader saves on a
   piece names the file's page; a position on a piece survives a rescan.
   Each test is run once with the offset left out of its path and seen to fail.
3. **Seams on the dev packs**, a development check. For each of the 29
   range-named members of Kaguya (24) and Oshi no Ko (5) in `Raw/` (`ls`), a
   prediction is written first: cut or whole and why, and for a cut each
   piece's volume and first page, from the subdirectories' file counts. The
   finder then runs over a scanned copy's stored fingerprints, and each
   difference in outcome or seam, and each long gap, is explained.
4. **Seams on Kobayashi, held out** (owner, 2026-11-22, option B): the seven
   packs in `Raw/Kobayashi-san Chi no Meidoragon` (v01-03, v04-06, v07-09,
   v10-11, v12-13s, _v01-07A, _v08-14A). Whoever develops the finder never
   runs it on them or reads results for them before the run. A prediction for
   each (where each volume's stretch starts and ends, or that the pack stays
   whole and why) and the pass criterion, with any page tolerance, are
   committed first; the commit time before the run is the proof of order, as
   in PR 1's pre-registration (`notes.md:28553`). The finder then runs once
   on them, with no change afterwards. Derive's automatic cuts go live only
   if it passes; if not, packs stay whole and the result goes to the owner,
   as O340's did. Measurements since 2026-11-22 read all seven packs (the
   lane's pre-check, 2026-12-20): their prints, slot counts and scores sit
   in print fix PR 1's dev evidence, O767's evidence, 5a's verdicts and 5e's
   real-material runs, and their pairs' runs and `span_b` in PR 1's dev
   scores. Whoever develops the finder opens none of those rows; the
   prediction is made from the directory listing and the subdirectories'
   file counts, and its commit lists those files. The held-out stands on
   these three conditions (owner, 2026-12-20).
5. **Real material, after the rebase.** PR 3's setup (a copy of
   `~/temp/manga-test` with the NAS's labels), served and scanned,
   with a prediction written first of where each piece lands (work, edition,
   shown copy or spare), which packs cannot be filed (§5's colour packs), and
   where the chapters paired with a cut pack stand (§5);
   each difference explained before merge. A Split survives a rescan, Undo
   re-cuts without scoring, and a position on an uncut pack keeps its page
   through a cut and a Split, no progress row deleted.
6. **Derive** run twice with no change writes nothing the second time; a cut
   marks the volumes read through, and each un-cut in §7 brings the waiting
   rows back; the uncut book's work is never folded; the rule-editor preview
   shows cuts without keeping them.
7. The usual gates, whole-branch review and mutation sweep.

## Left to the builder

- The migration, at the next free number when part B starts, and its
  shapes: the member's first page; C and the stretch,
  on `content_match`, which holds V only, or a table beside it; the Split
  record; a per-pack looked-up mark, where `match_lookup`'s range marks
  (`034_copies.sql:74-76`) do not serve.
- How the finder searches unclaimed pages for a further stretch.
- How derive keeps a pack whole when `joins::apply`, after the cut, cannot
  file a piece.

## Calls the owner approved (2026-11-22)

1. §1: a pack held by hand is not cut.
2. §2: every stored or keyed page number counts from the file's page 0.
3. §3: packs are looked up on their own, out of PR 3's volume index.
4. §4: the cut's three conditions, a missing volume keeping a pack whole,
   and seams at each stretch's start.
5. §5: one cut for every library.
6. §6: Split on any piece splits the whole cut.
7. §7: notes do as positions.
8. §8: Undo is offered on a split pack.

## Owner's calls (2026-12-20)

The refresh put five points to the owner, each where main had moved under an
approved decision or where the refresh found a gap. The owner took each
recommendation.

1. **§7: rows move.** Reading rows move onto the pieces on a cut and back on
   a Split, so one live row stands for each place; `How::Copy` goes. Before
   this, `How::Copy` left each row on the pack while `follow` never
   overwrites a held row, so after an un-cut a reader who had read on in a
   piece would have gone back to the page they stood on at the cut.
2. **§5: no chapter placement into a piece in this work.** A piece stands
   between volumes as the range book did; O937 records placing chapters by
   the piece that holds their pages, O902's chapters among them.
3. **Checks 4: the held-out stands**, on three conditions: no one on the
   lane opens the rows already recorded for Kobayashi's seven packs; the
   prediction comes only from the directory listing and the file counts;
   and the prediction commit lists the files that already hold their
   figures.
4. **§2: sidecar version 2** for any document holding a piece, so a reader
   that refuses a newer version refuses the piece rather than save a place
   on the wrong page. Part B's plan first confirms that the iOS app refuses
   a newer version.
5. **Two PRs.** Part A merges whatever the held-out result; part B merges
   only on a pass.
