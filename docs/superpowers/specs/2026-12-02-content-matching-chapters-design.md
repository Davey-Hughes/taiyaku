# Content matching PR 5: loose chapters

2026-12-02. Status: for the owner's review. The fifth PR of
`2026-11-15-edition-matching-by-content-design.md` (the parent design: §4
`:171-216`, Delivery item 5 `:283`), delivered as five PRs, 5a to 5e (Delivery).
It builds on PR 3, `2026-11-19-content-matching-volume-joins-design.md`
(merged), and on PR 4, whose two designs the owner approved on 2026-11-22 and
neither of which has merged: copies
(`2026-11-22-content-matching-copies-design.md` on branch `content-copies`) and
pack cuts (`2026-11-22-content-matching-pack-cuts-design.md` on branch
`content-packs`).

Sources: R1 is `~/.local/state/agents/taiyaku/chapters/recon-chapters.md` and R2
is `recon-fingerprints.md` beside it, both read on main 79c79d14; every citation
taken from them was re-checked on that commit. "NAS listing" is the owner's NAS,
listed read-only on 2026-12-02. Code paths are under
`crates/taiyaku-library/src/` unless they name their crate.

Markers: "owner, <date>" is the owner's ruling, not to be asked again.
"Controller's call" was put to the owner by the controller on 2026-12-02 and
drew no objection. "Controller's call, builder check" is the controller's
answer to a question a builder check raised on 2026-12-02, not yet put to the
owner. "New here" is a call made in this document. Each builder-check call and
each new-here call is listed under "Calls made in this document" for the owner
to check.

## Why

The owner is moving their manga off Komga onto the NAS taiyaku (owner,
2026-11-15). `Manga/Chapters` is held out of the NAS library for now, because a
loose chapter makes nothing a reader can open: a file whose name gives a chapter
and no volume is counted and dropped (`derive.rs:1929-1934`), and the
`attach-chapters` proposal it raises refuses to be accepted
(`proposals.rs:653-655`). Content matching does not reach it either, since only
the sole member of an edition in a work with a volume takes part
(`matches.rs:174-181`).

Much of that folder is filled by Titletree, which adds new chapters by
itself. The owner, 2026-12-02: "I want it to be a good experience when new
chapters are added without me explicitly checking on it", and "in general all
the Manga/Chapters should be handled well". Hand fixing now and then is
acceptable, "however in general when things are added to the library (either by
me or by a file just appearing that gets scanned like via Titletree), it should
be sorted into the libraries properly", and "for matching up these loose
chapters with existing chapters/volumes, the fingerprinting needs to work well".

### The material

From the NAS listing. Titletree's folder is
`/mnt/user/media 1/Manga/Chapters/Titletree/`, holding `mangas/` and
`thumbnails/`. Its files sit at
`mangas/<Source (EN)>/<Title>/<Translator>_<Chapter name>.cbz`: 636 CBZ files and
no image folders, 8 series from 3 sources. It sits under `Manga/Chapters` as a
Komga compromise; the owner will move it into a directory of its own in the
Manga library (owner, 2026-12-02; §2, Delivery).

| Source | Title | Files | Chapter numbers | Volumes held in `Manga/Volumes` |
| --- | --- | --- | --- | --- |
| Cuvra (EN) | RuriDragon | 156 | 63 distinct, 0–51; 51 of them in 2 or more copies | RuriDragon v01–v03 |
| Cuvra (EN) | Witch Hat Atelier | 11 | 96–99, each in more than one copy | Tongari Boushi no Atelier v01–v14 |
| MarshFen (EN) | Kobayashi-san Chi no Maid Dragon - Iruru wa Koi toka Wakarimasen! | 18 | 1–17, names carry `Vol.` | none |
| MarshFen (EN) | Miss Kobayashi's Dragon Maid | 58 | 142–195 | Kobayashi-san Chi no Meidoragon v01–v17 |
| Mossyharbour (EN) | Chainsaw Man | 57 | 176–232 | Chainsaw Man v01–v20 |
| Mossyharbour (EN) | Dandadan | 168 | 0–246, two files with no number | Dandadan v01–v17 |
| Mossyharbour (EN) | Sousou No Frieren | 30 | 118–147 | Sousou no Frieren v01–v14 |
| Mossyharbour (EN) | Spy X Family | 138 | 0.1–136 | Spy × Family v01–v15 |

Names look like `MangaPlus_Chapter 10_ Put It to Use.cbz`,
`VIZ Media_Chapter 8_ Chapter 8 - Volume 2 (1v0k).cbz`,
`_q_uintette_Vol.1 Ch.1 - Iruru and Taketo.cbz`,
`Mossyharbour_Chapter 0.1.cbz`, Frieren's `Chapter 118.cbz` with no
translator, and Dandadan's numberless `Mossyharbour_(1v0k).cbz` and
`(1v0k) f.cbz`. Some MarshFen Kobayashi names carry a volume:
`Vol.18 Ch.170.5 - Volume 18 Afterword`. RuriDragon's copies come from
MangaPlus, VIZ Media and others; Witch Hat's from K Manga, Umlix and Unknown.
Most of these chapters already sit inside volumes the owner holds: Dandadan
0–246 against 17 volumes, Spy X Family 0.1–136 against 15.

The rest of `Manga/Chapters` has tidier names (`One Piece - c1134 (2024).cbz`,
`Sousou no Frieren - Alt Translated - c001.cbz`,
`Kaguya-sama wo Kataritai - v01 c001.cbz`,
`Grand Blue Dreaming - c065_extra (2020).cbz`), among them `Sousou no Frieren`
(c138–c147), `Sousou no Frieren - Alt Translated` (c001–c140), `Spy × Family`
(c098.1–c125) and `Tongari Boushi no Atelier` (c082–c095). So Frieren's chapters
138–140 sit in three places. Several folder names differ from their volumes':
`Megami Cafe no Terrace` against `Megami no Cafe Terrace`,
`Kobayashi-san cno Meidoragon - Alt Translated` against
`Kobayashi-san Chi no Meidoragon`, and Titletree's `Spy X Family` against
`Spy × Family`.

The local test library `~/temp/manga-test` holds `Chapters/` with 10
of these series, copied 2026-11-15 (parent design `:295-303`), and no Titletree
files.

## What the owner asked for

Owner, 2026-12-02, unless dated:

- "volumes will be had where volumes are available, and loose chapters appear
  after that, which goes along with how you'd be reading".
- One series per title inside a library, whatever folder or source the files
  came from: Titletree's `Spy X Family` and the volumes' `Spy × Family` become
  one series.
- "for something like RuriDragon, I'm imagining inside a Library there's one
  series for RuriDragon, it starts with Volumes that have the chapters matched
  with all those, and then for the chapters that have no volumes, all those
  chapters that match together get into a single chapter entry and are listed
  after the volumes". The owner confirmed this sketch:

```
RuriDragon
  Volume 1
  Volume 2
  Volume 3
  Chapters after volume 3, up to 51   <- grows as Titletree adds chapters;
                                         shrinks when volume 4 arrives
```

- "continue should show a new chapter that was added in a series you've read up
  to that point".
- Standing since 2026-11-15: chapters newer than any volume form one "latest
  chapters" item after the last volume, which grows as chapters arrive, and
  chapters move into a volume once one collects them (parent `:44-46`).
  High-confidence content matches apply by themselves and can be split off;
  low-confidence ones are suggestions (parent `:38-42`). Of duplicate copies the
  best is shown and the rest kept as spares, with a per-library setting for
  "each copy its own edition" (parent `:47-49`); spares are admin-only (owner,
  2026-11-22; copies design `:37`).

## Goals

1. Every loose chapter in a library can be read in one of three places: inside
   the volume that holds it, as another edition of that volume; as an item of
   its own right after the volume it follows, for an extra or chapter range that
   no volume holds (owner, 2026-12-02; §6); or in its series' chapter entry,
   listed after the last volume.
2. A chapter that arrives later, from Titletree or by hand, is placed by the
   next scan and match pass with no admin action, once its title is linked to
   its volumes (controller's call 5).
3. A volume that arrives after its chapters takes them out of the chapter entry.
4. A chapter held in several copies is read once.
5. A reader's place and notes follow a chapter when it moves, and chapters read
   before their volume arrived count as read in that volume (controller's call
   4).
6. Continue brings a series back when a chapter arrives past the point the
   reader had finished, and shows the next volume already in the library when
   the reader finishes one (owner, 2026-12-02).
7. Titletree's folders are understood without a rule per source or per title.

## Non-goals

- A "Recently added" row under Continue, and a setting to turn the Continue and
  Recently added rows off: a separate task the owner asked for on 2026-12-02.
  The server already returns the newest works as `home.added`
  (`browse.rs:1626-1634`) and the web draws only Continue
  (`web/src/Library.tsx:702-704`). Continue can already be turned off by the
  browse module's `continueStrip` checkbox (`web/src/browseModule.ts:114-115`),
  which O132 asks to widen.
- Outside metadata: MarshFen volume lists, ComicInfo.xml (Approaches).
- Comic issues inside collected editions. PR 1's chapter rule covered issues too
  (`docs/notes.md:27878-27880`); this PR places manga chapters only.
- Readers switching between copies of a chapter (owner, 2026-11-22: spares are
  admin-only).
- Align suggestions on the Proposals screen, which are PR 3's follow-up. Chapter
  pairs under the bar are stored for it.
- A page index faster than brute force (PR 3 design `:37`).

## Anti-goals

- A chapter no reader can reach. Reading one twice beats missing one
  (controller's call 3).
- An extra that no volume prints, tucked into a volume by its number, where
  nobody will find it.
- A reading position or note lost because a chapter moved.
- A Split that a later scan reverses.
- A derive that gives a different library for the same inputs, or writes on a
  re-run where nothing changed (PR 3 design `:46-47`).
- A bar chosen or moved after a held-out page has been scored (volume test
  design `:21`).

## Constraints

What main does today (79c79d14), and what this design must live with:

- **A loose chapter makes no member.** Derive neither hashes nor stages it
  (`derive.rs:1863`, `:1929-1934`); the scan report counts its parent directory
  as "Unattached chapter directories" (`derive.rs:1153`;
  `web/src/ScanReport.tsx:342-344`;
  `crates/taiyaku-cli/src/library.rs:927-931`). The test
  `a_chapter_organised_directory_produces_members_and_no_work`
  (`derive/tests.rs:182`) is named for members the code does not make (R1 §1).
- **Loose chapters are fingerprinted already.** PR 2's pass reads every claimed
  unit of a library with matching on, loose chapters included, and finds their
  digests itself (`fingerprints.rs:146-151`; `fingerprints/tests.rs:131-137`).
- **The server scores V only** (`taiyaku-serve/src/volume_match.rs:96-131`). C,
  the score PR 1 built for chapters, exists only in the CLI's test-only
  `match_experiment` (`crates/taiyaku-cli/src/main.rs:72-73`;
  `match_experiment/features.rs:28-61`). V divides by the longer side, so a
  chapter's V against its volume is at most its slots over the volume's, under
  the floor of 0.6 below which no pair is stored (`matches.rs:24`).
- **Each file is looked up once**, against its 3 leaders (`volume_match.rs:134`,
  `:158-192`; `matches.rs:220-224`; O392). A chapter asking for its volume is
  the direction PR 1 measured: a member holding the chapter led 543 of 556 dev
  chapter queries and 309 of 314 held-out ones (`docs/notes.md:28195-28196`,
  `:28361-28362`). A volume that arrives after its chapters cannot name them all
  among 3 leaders, and the chapters are not asked again.
- **Names.** The chapter reading takes the first marked number in a name
  (`taiyaku-read/src/naming.rs:216`), so `C9 Scans_Ch. 12` reads as chapter 9
  (R1 §2); `Ch.  7` with two spaces is no chapter (O49). A name giving a volume
  and a chapter (`Vol.18 Ch.170.5`) groups with that volume
  (`derive.rs:1300-1302`), so one MarshFen chapter makes an edition of volume 18
  (R1 case b). Rule 1 names the series after the first folder under the root
  (`schema/003_scanner.sql:130`), so Titletree's files take the source
  (`Cuvra (EN)`) or `Titletree` as their series, depending on where the root
  sits; rule 4 can take a series out of a chapter title holding " v"
  (`003_scanner.sql:133`; R1 §2).
- **Series order.** A series lists its works by `w.volume, w.id`
  (`browse.rs:1227`), and its cover falls back in the same order
  (`browse.rs:622`). SQLite sorts NULL first, so a work with no volume lists
  before volume 1 and can stand as the series cover.
- **A volume-less work's identity.** It is found again only through a file path
  in its hub edition (`derive.rs:3250-3270`), and its key hashes the hub
  edition's members (`derive.rs:2327-2331`). A volume work has an address of its
  own, its series and volume (`derive.rs:3210-3229`).
- **Reader state** is kept per user, work and edition key, and a position or
  note names its page by member digest, copy, page and half (`state.rs:33-42`).
  `fold::move_edition` moves a whole edition's state (`fold.rs:1967-1979`) and
  `fold::absorb` a whole work's (`fold.rs:1715`). Nothing moves the state of
  part of an edition.
- **Continue.** `browse::home` lists works holding a progress row of this reader
  with `completed_at` NULL, newest first (`browse.rs:1599-1609`). `put_progress`
  leaves `completed_at` alone (`state.rs:217-219`), and no other code outside
  tests writes it (`fold.rs` only copies it), so a finished volume never leaves
  Continue. A work with no progress row never enters it. The schema says read
  status is derived, "read is slot at the last slot"
  (`schema/001_initial.sql:205-209`), but `home` does not derive it, and nothing
  computes a series' next unread work (R2 §4).
- **The gate on chapter matches.** PR 1 found no chapter bar
  (`docs/notes.md:28151-28155`), and until a rule passes, every content match is
  a suggestion (owner, 2026-11-17; O340, `docs/status.md:2016`).
- **Hand wins** only by a rule's literal `set_series` or an admin's hand title,
  volume or series (owner, 2026-11-19; PR 3 design `:171-179`).
- **One library.** A pair applies only where one library with matching on
  reaches both files (PR 3 design `:114-116`), though derive groups works across
  libraries (`derive.rs:1304-1307`). The Titletree directory must therefore
  belong to the library that holds the volumes: the owner moves it into a
  directory of its own in the Manga library (owner, 2026-12-02; §2).
- **Cost.** PR 1's NAS timing read `Manga/Chapters`, 24.8 GB, in 0.08 h and
  fingerprinted it in 0.12 h at 4 threads (`docs/notes.md:28436`). The lookup
  compares a file's slots with every informative slot of the files sharing a
  library, by brute force (`volume_match.rs:158-182`).
- **PR 4.** The copies PR brings the spare record, the copy pick and the
  per-library setting this design reuses, and its migrations come before this
  design's. Main deploys to the NAS on every merge (PR 3 design `:65-66`).

## Approaches

The owner chose between two ways of placing a chapter on 2026-12-02. Both need
the groundwork in "Rulings and calls".

- **A. The pages place every chapter.** Each chapter goes into the volume its
  pages match, and whatever matches nothing goes into the chapter entry. Simple,
  but every miss lands out of order: an unmatched Dandadan chapter 45 makes the
  entry read "chapters 45, 147–246", and those misses are the hand fixes the
  owner wants to avoid.
- **B. The pages set anchors and chapter numbers fill the gaps. Chosen by the
  owner, 2026-12-02.** The pages place every chapter they are sure of. A chapter
  they miss goes where its number falls: 45, between 44 and 46 that both sit in
  volume 6, goes into volume 6. The chapter entry starts after the last chapter
  the pages placed. The risk is an extra such as 100.5 that no volume printed:
  tucked into a volume by its number, it vanishes from reading. So fractional
  and extra chapters go by their pages only. One that nothing matches is an item
  of its own right after the volume it follows, or sits in the chapter entry
  past the last volume (owner, 2026-12-02; §6). B needs only a sure match near
  the end of each volume, since a chapter between two volumes' anchors is scored
  against both (§4). *Its number half does not ship: 5a's line 6 failed on held
  out, and the owner ruled on 2026-12-13 that no chapter is placed by number
  (O765; §4).*

Dropped (controller's call): outside metadata and names alone. The owner wants
fingerprinting, outside data needs the network, and many sources carry no volume
numbers. Volume markers in names (MarshFen `Vol.18 Ch.170.5`, VIZ
`Chapter 8 - Volume 2`) serve as hints only.

These are this document's A and B; the parent design's A, B and C (`:107-121`)
chose how candidates are found.

## Rulings and calls

Owner (do not re-ask): match by content, high confidence automatic but separable
(2026-11-15); content finds the candidates and names break ties (2026-11-15);
one latest-chapters item after the last volume (2026-11-15); the best copy
shown, the rest spares, with a per-library setting (2026-11-15); matches in
their own table (2026-11-16); until a rule passes, every content match is a
suggestion (2026-11-17); hand wins only by a literal `set_series` or an admin's
hand edit (2026-11-19); spares are admin-only (2026-11-22); and on 2026-12-02
approach B, the RuriDragon shape, one series per title in a library, new
chapters sorted with nobody checking, and Continue showing a new chapter. At
about 13:15Z the same day the owner answered this document's three open
questions: Titletree moves into a directory of its own with one edition key (§2,
Delivery); an extra no volume's pages take is an item of its own right after the
volume it follows, or sits in the chapter entry past the last volume, and a
chapter with no number goes at the entry's end (§6); and Continue shows the next
volume already in the library when a reader finishes one (§8). On 2026-12-13 the
owner ruled that no chapter is placed by number (O765; §4), that trim and crop
misses are a known limit (O767), and that 5e ships as three PRs (Delivery).

The owner's words of 2026-12-02 also settle three questions a builder check
raised: a volume's own file is always the copy shown for that volume ("volumes
will be had where volumes are available"; §4); copies link two directories of
chapters into one series, anchored or not (one series per title in a library;
§4); and a series with no volume held is one chapter entry, whatever volume
markers its names carry ("for the chapters that have no volumes, all those
chapters that match together get into a single chapter entry"; §6).

Controller's calls, told 2026-12-02, no objection:

1. A chapter a volume already holds joins that volume as another edition (parent
   `:176-180`), out of the reading order but switchable.
2. Several copies of one chapter: one shown, the rest kept as spares, as
   duplicate volume copies are.
3. When taiyaku cannot tell whether a volume holds a chapter, it shows the
   chapter: reading one twice beats missing one.
4. When a new volume collects chapters already read, they count as read in that
   volume.
5. Linking a Titletree title to its volumes happens once per series; after that,
   new chapters need nothing from the owner.

Groundwork either approach needs, told to the owner on the same day and part of
this design:

1. Measure first, on the owner's real files including Titletree's (PR 5a).
2. A new volume re-checks its series' chapters (§3).
3. Progress moves with a chapter into its volume (§7).
4. Continue brings a series back when a new chapter arrives (§8).
5. Titletree's `Source/Title` folder layout is read, so a new source needs no
   setting up (§2).

## Design

### 1. What a chapter is

- A file or image folder whose name gives a chapter number is a chapter,
  whatever volume number its name also gives. That volume number is a hint
  (controller's call, under "Approaches"): it ranks lookup candidates and breaks
  a tie in §4, and never makes a volume's work. It joins one only in a library
  with matching off, where names place chapters as on main (§4). This ends R1's
  case (b), where `Vol.18 Ch.170.5` made an edition of volume 18 out of one
  chapter.
- A chapter phrase inside the series' own title can be the title's (O836,
  `2026-12-11-chapter-in-series-title-design.md`).
- A chapter inside a folder the rules read as a volume (`Series - v01/c001/`)
  stays part of that volume's member, as today (`derive.rs:1820-1856`).
- **An extra** is a chapter whose number has a fractional part (`100.5`, `0.1`)
  or whose name marks it extra (`c065_extra`, which today reads as chapter 65).
  The builder settles the marking words and checks them against the NAS listing.
- **A numberless chapter** is a file in a Titletree title folder (§2) whose name
  gives no number, as Dandadan's two. Elsewhere a file with neither a volume nor
  a chapter stays its own book, as today.
- **A chapter range** (`c182-228`, `c001-010`) is never read as its first
  chapter and never placed by its number (controller's call, builder check,
  revised after the owner's 2026-12-02 ruling on extras). Its pages may place it
  inside a volume as they place any chapter (§4 step 1). When they do not, it
  goes where an extra the pages put in no volume goes (§6): an item of its own
  right after the volume its first number follows, or, past the last volume, in
  the chapter entry at its first number's place. Main reads such a name as its
  first chapter (`naming.rs:216`) and counts and drops it as a chapter with no
  volume (`derive.rs:1929-1934`), so today the 19 One Piece Cover Stories files
  in the test library's `Volumes/` cannot be read. Under this rule they can, and
  goal 1 has no exception.
- An admin's hand chapter number, kept by digest (`member.chapter_declared` and
  its source: `librarydoc.rs:12-14`, `:196-205`), wins over the name. Once 5c
  makes loose chapters members, this existing edit reaches them and fixes a
  misread such as `C9 Scans`.

### 2. Titletree's layout (groundwork 5)

- Wherever it sits under a root, a path `mangas/<Source (LANG)>/<Title>/<file>`
  is read as Titletree's. The series is `<Title>`, every file is a chapter (§1),
  and a series taken from the file name does not replace the title. The language
  tag gives the edition's language where no rule set one.
- It is a seeded rule, so it shows in the rule editor and an admin can change it
  (new here). A rule that reads a series from a path never holds a file against
  content (owner, 2026-11-19), so content can still move `Spy X Family` into
  `Spy × Family`.
- `thumbnails/` beside `mangas/` is not read (new here). A folder of images is a
  book today (R1 case c), and an admin could exclude it with the root's exclude
  globs (O92), but the point of the layout is that nobody has to.
- A new source folder or title folder needs no rule and no admin action. The
  reading works whether the folder stays under `Manga/Chapters` or moves to its
  own directory.
- **One edition key for the whole Titletree directory** (owner, 2026-12-02).
  Titletree moves out of `Manga/Chapters` into a directory of its own in the
  Manga library, such as `Manga/Titletree`, where the seeded rule reads it.
  Every file there takes that directory's key, whatever its source or translator,
  so official publishers (MangaPlus, VIZ Media, K Manga) and translation
  groups share one key. In a volume its chapters form one edition a reader can
  switch to (§4); in the chapter entry the best copy of each chapter shows (§5).
  The seeded rule sets no key or kind: the owner sets the key, kind and language
  when adding the directory, on its row on the library page
  (`web/src/RootRow.tsx:285-308`). Suggested: key `en-web`, kind `fan`, language
  `en` (controller's call, not yet put to the owner). Moving the folder is an
  owner step at deployment (Delivery).

### 3. Matching chapters (groundwork 2)

The match pass finds and stores chapter pairs; derive decides what they do (§4),
as with volumes.

- **Taking part.** A loose chapter takes part beside the volumes, with its
  fingerprint, where a library with matching on reaches it (PR 3 design
  `:108-116`). A chapter placed in a volume (§4) still takes part as a
  chapter, never as a volume: the pass tells a chapter by its own reading, not
  by the work it sits in, since its placement rests on its own lookup's pairs
  (content matching PR 5e-1, 2026-12-13).
- **Score.** C, PR 1's containment score: the slots in paired runs of at least 4
  over the chapter's slots, times the same over the stretch of the volume those
  runs cover (`match_experiment/features.rs:10`, `:28-61`). The server's copy is
  held equal to the CLI's by a test, as PR 3's V is (`docs/status.md:417`). The
  pack-cuts design scores packs with C too (`:132-133` on `content-packs`);
  whichever of the two lands first brings it.
- **Chapter in volume.** A chapter asks and volumes answer. A stored pair keeps
  C, the runs, and the page range of the volume the chapter covers (`page_runs`,
  `volume_match.rs:222`): the chapter-to-volume map of parent `:176-180`.
- **Chapter against chapter.** Two chapters are copies only when their numbers
  are equal and their pages match at 5a's copy bar. Pages alone will not do: two
  different Bisque Doll extras, `c023.5` and `c055.5`, lined up page for page at
  V 1.0 (`docs/notes.md:28313-28319`), and PR 1 scored no chapter from two
  translators (`docs/notes.md:27905-27911`).
- **A new volume re-checks.** When the pass indexes new volumes, every chapter
  without an anchor (§4) in a library they share is checked against them. Which
  side asks is the builder's choice from 5a's figures: the chapter, the
  direction P2 measured, or the volume with more leaders than 3, if 5a shows
  that finds every chapter it holds. The check cannot pick chapters by series
  name, since `Spy X Family`'s chapters sit in another series until they are
  placed.
- **Bars.** 5a's, frozen. Pairs from a floor up are kept for suggestions, as PR
  3 keeps V from 0.6.

### 4. Placement (approach B)

Every derive places every chapter from the stored pairs and the rules; a
chapter's name only breaks a tie its pages leave (step 1). A chapter an admin
put in a volume by hand (§9) stays there, and the steps below place the rest.
In order:

1. **Anchor.** A chapter whose best pair reaches 5a's chapter-in-volume bar goes
   into that volume. Best means highest C: alt `c072` cleared PR 1's exploratory
   line against v09 and scores 0.91 against v10, whose contents page lists it
   (`docs/notes.md:28282-28285`). A split pair never anchors. The pair must
   also cover at least 8 of the chapter's slots, since a short side always
   aligns (`docs/notes.md:1904-1916`), and no more slots than the volume
   holds: a chapter longer than its volume holds it rather than sitting in it.
   Its volume's file must sit in a group with a volume, no range end and no
   entry, so a range book (`v01-03`) stands beside the volumes it collects and
   anchors no chapter, and no chapter is placed through another chapter filed
   beside its volume; and one library with matching on must reach both files
   (Constraints, "One library"). Where the best C is equal in two volume works,
   the one whose number the chapter's name reads wins; where the name reads
   neither, the chapter stays in its entry, since no number may break the tie
   (O765). Two copies of one volume at an equal best C are one work, so no tie
   (content matching PR 5e-1, 2026-12-13); among them placement prefers a copy
   its edition shows, then the smaller digest (content matching PR 5e-2).
2. **Copy.** A loose chapter with no anchor of its own whose copy set (§5)
   holds anchored chapters, all of them in one volume group, goes into that
   volume under its own edition key, where every rule but the pair permits it:
   not from an entry an admin gave a series, held only where that volume group
   stands in its series (with a host work's hand not holding a chapter against
   an anchor whose volume file is a guest on that same work, and a guest
   reading its host's hand only while this derive still joins it), and one
   library with matching on reaching both the follower and that anchor's volume
   file. A set anchored in two volume groups leaves the unanchored copy in its
   entry, as a tie its name cannot break does (content matching PR 5e-2).
3. **Number, inside a volume: not shipped.** No chapter is placed by number
   (owner, 2026-12-13, O765). A chapter its pages do not place goes where steps
   5 and 6 send it: the chapter entry, or §6's place for an extra, range or
   numberless chapter.
4. **Number, between two volumes: not shipped**, nor its placement-time score
   or its tie rule (owner, 2026-12-13, O765). A chapter between two volumes'
   anchors that its pages do not place goes where steps 5 and 6 send it.
5. **Extras, ranges, numberless and short chapters.** An extra, a chapter range
   or a numberless chapter goes by its pages only (owner, approach B; for a
   range, §1). One the pages put in no volume goes where §6 lists it (owner,
   2026-12-02): an extra or range as an item of its own right after the volume
   it follows, or in the chapter entry; a numberless chapter at the entry's end.
   A chapter under 8 slots never anchors, since a short side always aligns
   (`docs/notes.md:1904-1916`); it goes to the chapter entry, as does a
   `vN cM` file whose pages do not confirm volume N in a library with matching
   on (owner, 2026-12-13, O765; Conflicts 2).
6. **Everything else goes to the chapter entry** (§6): every chapter its pages
   place in no volume, and every chapter of a series with no anchor (owner,
   2026-12-13, O765).

*Steps 3 and 4 do not ship. 5a's line 6 failed on held out (O765), and the
owner ruled on 2026-12-13 that no chapter is placed by number: a chapter the
pages do not place goes to the chapter entry, approach A's behaviour, or where
§6 lists an extra, range or numberless chapter. The scan report counts the
chapters left in the entry (§9).*

**With matching off**, nothing anchors and names place a chapter as on main
(controller's call, builder check): a `vN cM` chapter joins volume N by its name
where volume N is held (`derive.rs:1300-1302`), as "Into a volume" below
describes. Every other chapter goes to the chapter entry in number order,
including a `vN cM` chapter whose volume is not held (§6; Conflicts 2), except
that an extra, range or numberless chapter goes where §6 lists it.

What a placement does:

- **Into a volume.** The chapters placed in one volume under one edition key
  form an edition of that volume's work, in number order, with their alignment
  stored so ⇄ lights (controller's call 1; parent `:176-180`). The Titletree
  directory is one key, so its chapters in a volume are one edition, whichever
  source directory they came from (owner, 2026-12-02; §2). A volume's own file
  is always the copy shown for that volume, and its hub stays its hub (owner,
  2026-12-02: "volumes will be had where volumes are available"). Chapters never
  compete with it for PR 4's pick, whatever their key or page height. Under a
  key of their own they are an edition a reader can switch to. Where their key
  already holds a whole copy of the volume (an alt directory holding both volumes
  and chapters), they are spares of that copy, where PR 4 would have ranked them
  against it by page height (copies design `:84-88`, `:122-130`; Conflicts 2);
  for each anchored chapter filed as its volume's spare, 5e-2 sets its spare
  offset to the pages before its volume file plus its anchor's first run's
  volume start less that run's chapter start (the first run by chapter page,
  clamped at 0) when both files' page counts match the pair and the run is in
  bounds, so a reader on it opens the volume page its pair found, otherwise
  keeping its copy's offset. *Content matching PR 5e-2 aligns each
  chapter edition of a volume's work holding anchored members (every member a
  chapter) with each other edition showing, as a member, a volume file an anchor
  pairs with: one solver alignment per volume edition from those anchors' runs,
  each side offset by the pages of the members before its file, directed hub
  first then better kind then smaller key, runs taken in from-side order with
  gaps filled on the from side, the lowest anchor floor kept, a person's
  alignment kept intact, unchanged alignments not rewritten, and any other
  solver alignment touching that chapter edition dropped and counted in
  `dropped_alignments`. An anchor gives no run and counts in
  `unwritten_alignments` ("Alignments not written for volumes joined by
  content", O400; owner, 2026-12-15) where its pair's page counts disagree with
  either file's, where a run is out of bounds or overlaps within the anchor or
  with an earlier taken anchor on either side, or where no edition shows its
  volume file (it is a spare); an anchor whose pair has no runs gives nothing
  without counting. A chapter filed as a spare (of its volume's copy or of
  another copy of its chapter) gives nothing and counts nothing. A copy follower
  placed through its anchored copy has no volume pair of its own, so where it is
  the copy shown in the chapter edition ⇄ leaves its pages unpaired (`O910`).*
  *Since O910 closed, such a follower takes its runs through the anchor nearest
  it over its copy links (fewest links, then the digest order of the copies
  along the way, the one nearer the follower first): each of its pages
  carried through each copy pair in turn and then the anchor's pair, page for
  page, at the lowest of those pairs' floors, and held to the anchor's rules
  above; a copy pair numbering a copy's pages otherwise than the next pair does,
  or with runs out of bounds, of two lengths or pairing a page twice, gives no
  run and counts in `unwritten_alignments`, and on the follower's route the
  anchor's own pair is checked the same way. An anchor's own runs are checked
  for bounds and overlap but not length, so an anchor pair with runs of two
  lengths refuses its followers while the anchor is still aligned from them,
  though no scan stores such a pair: `volume_match::page_runs`, which makes
  every chapter pair's runs, grows both sides of a run together. A follower is
  aligned only where no anchor of its set, and no follower of it shown
  earlier, is in the same chapter edition, so a follower beside its own anchor
  takes none of the anchor's volume pages.*
- **Series.** A placed chapter takes its volume's series, and a directory
  follows its placed chapters as PR 3's directories follow their joined volumes
  (parent `:197-204`; PR 3 design `:194-207`): its other chapters move to that
  series' chapter entry. That is how Titletree's `Spy X Family` becomes
  `Spy × Family`; the series keeps the volumes' name (PR 3 design `:98-100`).
  *Built in content matching PR 5e-2, running after anchor and copy-follower
  moves and before the chapter copy pick. Each moved chapter (anchor or copy
  follower) tallies its origin — primary directory, parent path under it, and
  the series of the entry it left (`joins::origin`, following by primary where a
  file sits in two directories, O402; a Titletree title's origin is its own
  `mangas/<source>/<title>` directory, so two sources follow independently) —
  against the series the destination volume group stands in (`stands_in`,
  snapshotted before moves: an admin's hand series on works holding its files,
  reading a guest's host's hand only while this derive still joins it, else the
  group key's series; a group standing in no single series tallies nothing). The
  shared unique-lead rule (`joins::leads`) moves nothing on a tie. Every unheld
  loose chapter remaining in an unheld entry whose origin leads to another
  series moves, under its own edition key, to that series' entry for the
  libraries reaching its primary directory (created where none stands), staying
  counted in `chapters_in_entries`. Directory follow refuses to move a chapter
  into a destination entry held by hand (by its address or its files), leaving
  it in its own entry so repeated derives do not oscillate. When an entry's
  members scatter across volumes and another series' entry, `derive::retire`
  retires its editions and keeps the empty work row (0 editions, listed nowhere)
  to preserve its address for reader state (§6).*
- **Copies link series.** Two directories holding copies of one another's
  chapters (§5) are one series, even where neither has an anchor (owner,
  2026-12-02: one series per title inside a library, whatever directory or
  source the files came from). 5a's copy rule sets how much evidence that takes
  (line 3).
- **Hand wins.** A chapter whose series a rule's literal `set_series` or an
  admin set stays in that series, and is placed inside it like any other (new
  here). A chapter an admin put in a volume stays in it (§9). *Since content
  matching PR 5e-1, a series an admin set on a chapter entry keeps that entry's
  chapters in it, and placement anchors none of them; once the entry's hand
  series is cleared, a rule's literal `set_series` is how to place them within
  a series ("Linking by hand"). For that case this departs from "placed inside
  it like any other" (controller's ruling, 2026-12-13, the owner's to confirm).
  In 5e-2, that entry hold also keeps its chapters from following a copy or a
  directory (and a hand-held destination entry accepts no directory followers),
  though its own copies still reduce to one shown per edition (§5); a host
  work's hand series does not hold a chapter against an anchor whose volume file
  is a guest on that same work (`held_in`), and a volume group reads a guest's
  host's hand only while this derive still joins it (`stands_in`).*
- **Linking by hand.** Where no chapter of a title lies inside a held volume,
  in its own directory or in one its copies link it to, content has nothing to
  tie the title to its volumes (Titletree's Kobayashi chapters 142–195 against
  volumes 1–17 may be such a case). The owner links it once with a rule giving
  the title folder a literal series, which the rule editor writes today; every
  later chapter in that folder follows the rule (new here: the durable form of
  controller's call 5). A hand series set on the entry is not the link: the next
  chapter's series is read from its path again, so it would not find that entry
  (read, not run).

### 5. Copies of a chapter (controller's call 2)

- Chapters with one number whose pages match at 5a's copy bar are copies. PR 4's
  pick shows one (an admin's pick, then taller pages, more pages, name order:
  copies design `:122-130`) and keeps the others as spares beside it, seen only
  by an admin. *Built in content matching PR 5e-2: a link is a readable
  `same_number` pair at or above the copy bar with at least 8 slots on each side
  (`chapter_matches::links_copies`), between two loose chapters whose current
  places are equal and not numberless (O779), with one library with matching on
  reaching both; copy sets are connected components of links, read across keys
  and entries (for §4 step 2, and inside an admin-series entry as in any other)
  and picked per edition. Within each edition (in a chapter entry or a volume's
  chapter edition), each set shows one copy by taller pages (a copy within 3% of
  the tallest tying), then more pages, then natural name order and digest — with
  no admin pick, since the pick route refuses chapter copies since 5c-1. In a
  full derive, a set's files are measured before ordering; an early pass
  measures nothing and leaves any group whose chapter copy order waits on an
  unmeasured height to the full derive. While any copy of a set sits under a
  paused directory and is not yet measured, the set holds whichever single copy
  of it the store currently shows as a member under that key (O320); where the
  store holds none or more than one, the steps decide. Set-aside copies are
  filed as spares under the shown copy (carrying any byte-identical spares they
  held), with no `shown_by`, `copy_of` or `automatic` on the edition. A reader's
  position on a set-aside chapter copy opens the shown copy's page through
  `past_spares`, clamping to that shown chapter's last page rather than the
  whole edition's when the shown copy is shorter; a note's stored slot is
  refreshed onto that page on derive and stays marked `stale` (`resolve_note`)
  until its own copy shows again.*
- Inside a volume, copies are found within one edition key, as PR 4 finds them;
  copies under another key are another edition. The Titletree directory is one
  key (§2), so RuriDragon's copies of one chapter, from MangaPlus, VIZ Media and
  others, compete for one pick. None is ever shown in place of the volume's own
  file (§4).
- In the chapter entry a number is read once per edition — copies sharing one
  edition key in one entry show one copy whichever directory holds them, while
  copies under two edition keys or in two entries with different reaching
  library sets stay apart: Frieren's 138–140, held in three directories under
  one key in one entry, show one copy.
- **Departure from copies spec §5** (owner, 2026-12-15, `O912`): where
  `Reach::spare` refuses to file a chapter copy as a spare beside the shown copy
  — either because some library reaching that copy does not reach the shown
  copy, or because a library reaching it has `each_copy_an_edition` ("Show each
  copy as an edition of its own") on — 5e-2 leaves that copy shown as a member
  beside the best copy rather than making an edition `<key>-N` of one chapter,
  which would cut the chapter edition's reading sequence. Both halves of
  `Reach::spare` are honoured in chapter entries and volume chapter editions
  alike. *Revised for volumes (owner, 2026-12-20 and 2026-12-22, `O768`): in
  a volume's chapter edition a copy that a library with the switch on reaches
  is an edition of its own, `<key>-N`, keyed and kept across derives as a
  volume's copy is (`copy_sets::file_apart`), and aligned with the volume by
  its own pair where it anchors, or through its anchored copy where it follows
  one (§4, `O910`); the shown copy stays in `<key>`, which stays whole for every
  library reaching it. Where a volume's own file is under `<key>` too, the
  chapters that stay are a `<key>-N` themselves, and the stored key holding the
  most of their files, looked for first in the volume's own work, is theirs
  before any copy set apart is keyed, or the copy would take it and a place on
  another chapter would open the copy's pages. A copy that only a library's
  reach keeps from being a spare stays shown beside the best copy there too, so
  a library that does not reach the best copy still reads the chapter in its
  place in `<key>`. In a chapter entry either kind stays shown beside the best copy
  (`O912`).* *Where the switches of the libraries reaching a copy differ
  (controller's call, 2026-12-22; `O912`): the copy is set apart only where
  every library that would lose the chapter by it, as it reaches none of the
  chapter's copies that stay in `<key>`, has the switch on. Otherwise it stays
  in `<key>` for every library: one with the switch off reads the chapter in its
  place, and one with it on that reaches the best copy as well reads both copies
  there. Where no library would lose the chapter, one switch sets the copy apart
  for every library reaching it.* *Each copy is compared with the best copy and
  then with each copy already kept beside it, and is a spare of the first of
  them that every library reaching it reaches (`copy_sets::chapter_copy_order`),
  so in a set of three a library out of reach of the best copy does not read the
  chapter twice for that alone. With the switch off again a copy set apart goes
  back into `<key>` by the same rules, as a member or a spare; places and notes
  made on `<key>-N` wait on that key until the switch is on again, unless
  another file takes it first (`O971`).*
- Two chapters with one number whose pages do not match are both shown
  (controller's call 3). Chapters with different numbers are never copies,
  however well their pages match. *Departure (owner, 2026-12-20, `O768`):
  two loose chapters placed in a volume by their pages are copies of each
  other whatever their numbers, where the pair placement chose for each names
  the same volume file and their runs cover exactly the same set of its
  pages, at the in-volume bar with 8 slots or more
  (`chapter_matches::same_pages`). They join the copy sets above: one shows
  under the usual pick, the others are its spares, and a Split of one sets
  apart every such chapter's pair into that volume. A volume prints each page
  once, so two chapters on its identical stretch are one chapter uploaded
  twice, as Titletree's Mossyharbour `Spy X Family` uploads v04's two extras
  under 18 numbers; the owner's 2026-12-09 ruling that a chapter goes with the
  volume printing its pages, whatever its number, supports it. Pages that
  only overlap, or the same pages of two copies of the volume, link nothing.
  Nor does a link by pages override what was measured or set by hand: none
  joins two chapters, or two sets, between which a stored `same_number` pair
  scores under the copy bar, so call 3 holds (one under `chapter_matches::FLOOR`,
  C 0.3, is never stored, so it keeps nothing apart), none joins two sets holding
  chapters on different pages of one volume file, as two copies of one number can
  be, since the set shows one chapter and the other's pages would go unshown, and
  none joins a set holding a chapter whose number the store holds as an
  administrator's, given by hand
  (`chapter_matches::page_links`). That number keeps a chapter shown only
  while the store holds it so: it is lost when the chapter is first placed in
  a volume, and when it becomes a spare, and the next derive can then fold the
  chapter (`O952`). A Split links by pages only between
  chapters derive put in that volume, each by the pair that places it there,
  which is the one the panel names (`copies::placing_pairs`).
  A link by pages joins two anchors, so each is aligned by its own pair and no
  copy follower's route (§4, `O910`) runs over such a link; a follower takes no
  runs beside a chapter linked to its anchor by pages, as beside the anchor
  itself, since the two cover the same volume pages. Nor does a follower read one
  to find its volume (§4, step 2): its copies by number alone decide.
  Outside a volume no file vouches for the pages, so different numbers stay
  apart there (`O935`), except where other copies of the two are linked by pages
  in a volume: a copy set reaches past the volume, so in a chapter entry the two
  are copies as well.*

### 6. The chapter entry

- One per series per set of libraries reaching its directories, listed after
  the last volume (owner, 2026-11-15 and 2026-12-02; per library, owner,
  2026-12-09, "a"; per reaching set, owner, 2026-12-10, "b"), so a viewer of
  two libraries that hold a series' chapters in directories of their own sees
  two entries for one series. It holds every chapter §4 put in no volume,
  except an extra or range listed between volumes (below), in number order,
  each number once (§5).
- **A loose chapter belongs to the entry of the libraries reaching the
  directory its member is filed under** (owner, 2026-12-10, "b", replacing
  2026-12-09's lowest-id library): each library holding that directory, or
  holding a directory it sits inside whose excludes admit it
  (overlapping-libraries decision 2; `reach::libraries_reaching`). So a
  directory linked to two libraries, or nested inside another library's
  directory, puts its chapters in one entry, which each of those libraries'
  pages and a grant of each list whole, titled only by the chapters it
  holds; each library's chapters elsewhere stay in its own entry. A library's
  page lists one entry for the series per set among the directories it
  reaches that hold the series' chapters, and no tile yet says which
  libraries an entry belongs to (O848). A byte-identical chapter in two
  libraries' directories stays one member, filed by its primary directory
  (overlapping-libraries decisions 12 and 14; owner, 2026-12-09); the other
  library sees that entry narrowed to the copy (O835).
- It grows as chapters arrive, shrinks as a volume collects them, and goes when
  it is empty (parent `:182-184`).
- **It lists after the last volume and never stands as the series cover while a
  volume can** (new here, for the cover). Both orders put a work with no volume
  first today (Constraints).
- **It keeps its work row** however its chapters change, so positions and notes
  stay on it. Found by a path in its hub edition, an entry whose chapters all
  changed in one derive would get a new row; it needs an address of its own, as
  a volume has (Constraints). The address is its series and its set of
  libraries (`work.entry_libraries`, the ids ascending, joined by commas;
  migration 42). An entry takes another entry's row by its files only where no
  entry stands at that row's address in the same derive, as after a Move or a
  link gave every chapter the row held another set. A deleted library's id
  stays in the address, and ids are never reused, so no entry stands there
  again and the row is found only by its files; where every chapter it held
  also changed, nothing finds it, and the entries its chapters joined take new
  rows while it keeps its slug and readers (owner, 2026-12-10, accepting
  that).
- **Its title names its range**, as in the owner's sketch, "Chapters after
  volume 3, up to 51". Chapters from a stretch whose volume is not held land
  here too (parent `:211-216`), so the range can have a gap. The wording is the
  builder's, tried by the owner on a live server.
- A series with no volume held is one chapter entry, whatever volume markers
  its names carry (owner, 2026-12-02: "for the chapters that have no volumes,
  all those chapters that match together get into a single chapter entry"):
  Titletree's Iruru, 17 chapters named from `Vol.1 Ch.1`, is one entry. The
  library grid lists it, since the grid lists only series holding a work
  (`browse.rs:734-736`).
- **An extra no volume takes is an item of its own** (owner, 2026-12-02), listed
  right after the volume it follows: Volume 14 · Extra 100.5 · Volume 15. The
  volume it follows holds the nearest chapter below the extra in number from its
  own directory. Numbers are compared within one directory, because two sources
  can number one series differently; a Titletree title's directory counts as
  one, all its translator prefixes together, since one source numbers a title
  one way (controller's call, builder check). Past the last volume, where
  that chapter sits in the chapter entry or no chapter of its directory sits in
  a volume, the extra sits in the entry at its number's place (owner,
  2026-12-02). A chapter range goes the same way by its first number (§1).
- An extra with no chapter of its directory below it goes right before the
  volume holding its nearest chapter above, or into the entry where that chapter
  is in the entry (new here): Spy X Family's 0.1, if no volume prints it, reads
  before volume 1.
- **A chapter with no number at all goes at the end of the chapter entry**
  (owner, 2026-12-02), as Dandadan's two do when no volume's pages take them.
- **Series order.** The series page lists the volumes in number order, each
  followed by the items of the extras that follow it, in number order, and then
  the chapter entry. An extra's item, like the entry, never stands as the series
  cover while a volume can, and keeps its work row through re-derives with an
  address of its own, so positions and notes stay on it. `w.volume, w.id` cannot
  say "after volume 14" (Constraints), so the series needs an order of its own,
  whose form is the builder's. 5c builds it for the entry; 5e-3 adds the items
  between volumes, since only placement tells which volume an extra follows.
  Until 5e-3 every extra and range its pages place in no volume sits in the
  entry at its number's place.

### 7. Reading state follows a chapter (controller's call 4; groundwork 3)

- When a derive moves a chapter from one work to another (from the entry into a
  volume or an extra's item, between two series' entries after a follow, back
  again on a Split), each reader's position and notes on it move to the same
  page of the same file on the new work, under the same edition key. No row is
  deleted; a row that cannot move waits on its old work, as the pack-cuts design
  keeps them (`:209-212` on `content-packs`).
- A reader whose position on the entry lay past the chapters a new volume
  collected counts that volume as read. A position inside a collected chapter
  moves with the chapter (above), and ⇄ reaches the volume's own page from
  there.
- Anchors are never rewritten (copies design `:202-203`).

### 8. Continue (owner, 2026-12-02; groundwork 4)

- **Finished is derived**, as the schema says
  (`schema/001_initial.sql:205-209`): an item is finished for a reader whose
  position is at its end. A finished item leaves Continue. An entry that grows
  past a finished position is unfinished again, and comes back.
- **A series comes back.** For each series whose furthest item a reader has read
  is finished, Continue also shows the next unfinished item after it in series
  order (§6), if one exists: a volume, an extra's item or the chapter entry. It
  opens at the first page the reader has not read. It sorts by the later of when
  that item arrived and the reader's last read in the series (new here).
- **The next volume shows too** (owner, 2026-12-02): a reader who finishes a
  volume whose next volume is already in the library sees that volume in
  Continue, the same way a series comes back when a new chapter arrives.
- `completed_at` keeps the meaning the schema gives it, "finished once and now
  re-reading" (`schema/001_initial.sql:206-207`).

### 9. Split, hand fixes, and what an admin sees

- On a volume's panel, a chapter edition lists each chapter with how it was
  placed: by its pages with its C, or by hand. Every placement by pages has
  Split, "not in this volume" (controller's call, builder check): a derive runs
  at once, and the chapter is never placed in that volume again by its pages
  (new here). Splitting a placement by pages sets its pair to `split`, as PR 3
  does. Undo works as PR 3's (PR 3 design `:228-237`). *No chapter is placed
  by number (owner, 2026-12-13, O765). Until 5e-3 builds these lines, Split
  and Undo, a chapter's card on the panel reads "Placed by its pages · 0.95",
  its pair's C to two decimals, where its pages placed it, read from its pair
  when the panel is served (owner, 2026-12-13); since 5e-2 the same label
  stands on a chapter copy too (owner, 2026-12-15): on any chapter card other
  than a shown member of a chapter entry, where no qualifying volume anchor
  pair exists, it reads the best readable `same_number` copy pair
  (`links_copies`) to another file of the same work when one library with
  matching on reaches both (within each kind, an equal best C prefers a file
  an edition shows as a member, then the smaller other digest, matching
  placement). `VolumePanel.tsx` gates `"Placed by its pages · C"` on
  `how === 'name'`, so carried byte-identical spares (`how === 'bytes'`) keep
  `"Same bytes as the shown copy"`. A shown member of a chapter entry, or a
  chapter joined by its
  name where no library with matching on reaches both files, reads "Found by
  its name", even beside a stored pair at the bar (controller's ruling,
  2026-12-13). The card is drawn on the edition holding the chapter: in that
  edition's copies where it holds a spare, and otherwise in a plain list of
  its files with no copy choice (controller's ruling, 2026-12-14); because
  `copies_of` lists every edition holding a spare, a chapter entry edition
  holding a copy set aside lists every chapter of that edition on the panel
  until 5e-3 reworks it (owner, 2026-12-15, `O911`); a set's copy edition
  keeps its set's row, where a placed chapter reads "Found by its name" (by
  reading).*
- **Put in a volume** (5e-3, admin only; controller's call, builder check). An
  admin puts a chapter into a volume they choose: the fix for a chapter whose
  number is wrong, and for an extra with a whole number that the extra-marking
  words miss. The placement is kept by the chapter's member digest, as a hand
  chapter number is (§1), with the volume named by its series and volume number,
  the address a volume's work is found by (`derive.rs:3210-3229`). Derive reads
  it as an input before pages and numbers, so a re-derive keeps it and nothing
  they find moves it: a hand edit wins, as it does over PR 3's joins (owner,
  2026-11-19; PR 3 design `:171-179`). Undo removes it and runs a derive.
- The spares of a chapter are listed and picked as PR 4 lists copies.
- A chapter's number can be set by hand (§1); a title is linked by a rule (§4).
- The scan report's "Unattached chapter directories" gives way to what a derive
  did: chapters placed by pages and by hand, kept in an entry, held as spares,
  and extras and ranges listed between volumes (§6). *Since content matching PR
  5e-1 it draws "Chapters placed in a volume by their pages", "Chapters joined
  to their volume by name" and "Chapters left in their series' chapter entry"
  together (owner, 2026-12-13); the count by hand and the items between
  volumes are 5e-3's.*
- `attach-chapters` is retired, as the parent ruled (`:256-259`): it is no
  longer raised and its refusal goes. That narrows O189. *Content matching
  PR 5c-1 did it: migration 40 deletes the proposals
  (`040_chapter_entry.sql`), and O189 narrowed on 2026-12-09.*
- The owner decides UI by trying it: a PR with a screen prototypes it on a live
  server with a copy of the test library before its tests are written (PR 3
  design `:249-250`).

## PR 5a: measure first (groundwork 1)

No product change. It takes the volume test's shape
(`2026-11-18-content-matching-volume-test-design.md`): each bar is computed and
committed before any held-out file is fingerprinted, a held-out pass that
depends on relabels is reported as "passes after N relabels"
(`docs/notes.md:27969-27973`), and no bar moves after a held-out score.

- **Material.** Dev: the chapters PR 1 scored. Held out: series whose chapters
  no measurement has scored but for ten the 2026-08-13 credit survey aligned,
  from Titletree and `Manga/Chapters`; the 5a design
  names them and the owner confirms them, as on 2026-11-18. 5a copies,
  read-only, the Chapters series the test library lacks into its `Chapters/`,
  and the Titletree folder into a directory of its own with one edition key, as
  the owner will lay it out on the NAS (§2).
- **Truth.** As PR 1 took it: names that give the volume, and printed contents
  pages (`docs/notes.md:27774-27785`). The 5a design says where Titletree
  chapters get theirs.
- **What it scores**, each on its own line:
  1. A chapter in its volume, against the same chapter in the neighbouring
     volumes and in other series' volumes: the chapter-in-volume rule on C, with
     §4's highest-C choice. PR 1's exploratory line (0.6102,
     `docs/notes.md:28216-28219`) was set after the dev scores and informs this
     rule only.
  2. Chapters after the last held volume, against every volume: the false
     anchors B would make.
  3. One chapter from two translators or sources, a positive class PR 1 had none
     of, against different chapters of one series, .5 extras and remade
     one-shots included: the copy rule, number check and all. PR 1's highest
     chapter-against-chapter negatives reached C 0.8667 on dev and V 1.0 held
     out (`docs/notes.md:28135-28140`, `:28313-28319`). The same rule decides
     when copies link two directories into one series (§4).
  4. Chapters under 8 slots, extras and chapter ranges: reported; never
     automatic unless a rule covers them.
  5. The lookup both ways: a chapter's volume among its leaders, and a volume
     that arrives after its chapters finding each of them by §3's re-check.
  6. Approach B itself, with a bar of its own frozen with the others
     (controller's call, builder check): for each held volume, how far its last
     anchor lies from its last chapter, how many chapters B places by number,
     and how many of those land where the truth puts them. The chapters between
     two volumes' anchors, which §4 step 4 scores against both, are counted on
     their own.
  7. The parser over every name in the material: the number, extra mark, chapter
     range and volume hint read from each, listed for the owner (§1).
- **Outcome.** A rule that passes may apply automatically from 5e on. If the
  chapter-in-volume rule fails, anchors stay suggestions and placement comes
  back to the owner before 5e is planned. If the copy rule fails, chapters with
  one number are all shown (controller's call 3) and copies link no series. If
  line 6 fails, 5e places no chapter by number: a chapter the pages do not place
  goes to the chapter entry, as under approach A, and the owner is told (§4).
- **Delivers** the harness changes under
  `crates/taiyaku-cli/src/match_experiment/`, the frozen bars in a new file
  beside PR 1's `bars.json` and O340's `volume_test/bar.json`, the result in
  `docs/notes.md`, and its rows in `docs/status.md`.

## Delivery

Five PRs in this order. 5b onward merges after the copies PR, which brings the
spare record and the pick. Each leaves main working, and each is small enough
for one session (project `CLAUDE.md`: one session per PR). The owner keeps
`Manga/Chapters` out of the NAS library until 5e merges (new here). *Since
the owner's ruling of 2026-12-13, 5e is three PRs, and `Manga/Chapters`,
`Manga/Extras` and the Titletree directory stay out of the NAS library until
5e-3 merges.*

Moving Titletree is an owner step at deployment (owner, 2026-12-02): once
taiyaku's Manga library is set up, the owner moves the folder into a directory
of its own such as `Manga/Titletree`, points Titletree there,
and adds the directory to the Manga library with its key, kind and language
(§2). Komga reads the same folders, so the move takes those chapters out of
Komga, which the owner accepts: "that is ok to do once taiyaku's manga library
is set up". The new directory stays out of the NAS library until 5e, as
`Manga/Chapters` does, so the move waits for 5e too: made sooner, it would leave
Titletree's chapters in neither Komga nor taiyaku (new here). *Since the
owner's ruling of 2026-12-13, both wait for 5e-3.*

1. **5a: measurement** (above). Needs nothing merged and can start now.
2. **5b: chapters in the match pass** (§3): chapters take part, the server's C,
   chapter pairs stored with their page ranges, copy pairs, the re-check on new
   volumes. It applies nothing, so main reads as before; the pass's time and
   resident memory on the test library are measured.
3. **5c: the chapter entry** (§1, §2, §5, §6 short of its items between volumes,
   §4's rule for matching off, and §9's report and the retirement of
   `attach-chapters`): loose chapters become readable. Nothing is placed in a
   volume by pages or numbers yet, so in a library with matching on every
   chapter of a series goes to its entry, and a series with volumes shows
   chapters its volumes also hold. That is the safe side of controller's call 3.
   In a library with matching off, a `vN cM` chapter joins held volume N by its
   name, never in place of the volume's file. Every extra and chapter range sits
   in the entry at its number's place and every numberless chapter at its end,
   and the series order lists the entry after the last volume (§6).
4. **5d: reading** (§7, §8): reader state follows a chapter between works, and
   Continue, including the next volume already in the library when a reader
   finishes one (owner, 2026-12-02).
5. **5e: placement**, in three PRs (owner, 2026-12-13). No chapter is placed by
   number, since 5a's line 6 failed (O765).
   - **5e-1, placement by pages** (§4 step 1 and "Into a volume", the match
     pass deriving once a chapter pair reaches its bar, §9's report counts and
     the panel's label): anchors, the entry losing what volumes hold,
     readers' places following through 5d's follow, and volumes counting as
     read.
   - **5e-2 (shipped)**: directories following their placed chapters (§4
     "Series"), copies of one chapter by their pages (§5, §4 step 2), the match
     pass deriving once after chapters when a copy pair reaches its bar, the
     panel's label on copies (§9), ⇄ between a volume's editions and the
     chapters placed in it (§4 "Into a volume"'s alignment, §7), and a volume's
     spare chapter opening on the volume page its pair found.
   - **5e-3**: §9's chapter lines, Split, Put in a volume and Undo; §6's
     extras and ranges the pages put in no volume listed after the volume they
     follow; and copies linking two series with no anchor (§4 "Copies link
     series").

The controller suggested three build PRs: matching; placement with copies, the
entry and Titletree's layout; then progress and Continue. Two things in the code
change that. Placement with the entry is more than one PR's work. And placement
moves single chapters between works, which needs §7 in place first, since
nothing in the code moves the reader state of part of an edition
(`fold.rs:1967-1979`, `:1715`). With the entry first and placement last, the
owner can read Titletree's chapters on a scratch server from 5c on.

## Checks that prove it

- Each rule of §1 to §9 has a derive test on fixtures where right and wrong
  differ, each watched failing with its defect applied by hand: an extra tucked
  in by its number, copies across two numbers, the entry before volume 1 or as
  the cover, a position left on the old work, chapters with taller pages shown
  in place of a volume's file, a chapter range read as its first chapter, an
  unplaced extra or range after the wrong volume or in the entry when a held
  volume follows it, an extra's item as the cover, a numberless chapter
  anywhere but the entry's end, two Titletree sources' chapters in one volume
  split into two editions, a chapter placed in a volume by its number, where a
  number places nothing (O765), a hand placement lost on a re-derive.
- A derive run twice writes nothing the second time, and the rule-editor preview
  shows placements without keeping them (PR 3 design `:280-281`).
- For 5c and 5e, real material: a copy of the test library with 5a's Titletree
  copy, served and scanned. A prediction written before the run says, per
  series, which chapters go into which volume and how, which extras and ranges
  stand between volumes, what the entry holds and which copy shows, and where
  the 19 One Piece Cover Stories ranges land. Every difference is explained
  before merge.
- For 5d, in a browser: a position on a chapter survives its move into a volume
  and a Split back, Continue shows a series again when its entry grows past a
  finished reader, and finishing a volume puts the next volume already in the
  library in Continue.
- The usual gates, a whole-branch review and a mutation sweep for each PR.

## Left to the builder

- The storage shape for chapter pairs and placements, and the migrations,
  numbered after PR 4's.
- How the chapter entry and an extra's item are works and editions: their
  addresses, their keys, and how the entry reads each number once across
  directories.
- The storage of §6's series order.
- The bars and floors, which 5a sets.
- UI wording: the entry's title, the panel's placement lines, the report's
  counts.
- The words that mark an extra, and the exact Titletree pattern, each checked
  against the NAS listing.
- Which side asks in §3's re-check, from 5a's figures.
- How near its end a position counts as finished, and across which editions.
- Whether hand placements also ride in the library document, as a hand
  chapter number does (`librarydoc.rs:12-14`): 5e-3's.
- Which name a series takes when copies link two directories whose names differ
  and neither has an anchor.

## Calls made in this document

For the owner to check:

1. §1: a name carrying a chapter range is never read as its first chapter nor
   placed by its number; its pages may place it in a volume, and when they do
   not it goes where an extra no volume takes goes, by its first number (§6;
   controller's call, builder check, revised after the owner's 2026-12-02 ruling
   on extras).
2. §2: Titletree's layout is a seeded rule an admin can edit, and its
   `thumbnails/` folder is not read.
3. §2: the Titletree directory's suggested key `en-web`, kind `fan` and language
   `en` (controller's call, not yet put to the owner).
4. §6: chapter numbers are compared within one directory, and a Titletree title
   folder is one directory, all its translator prefixes together (controller's
   call, builder check).
5. §4: a chapter with no anchor goes where its copy in another directory went.
6. §4: a chapter numbered below the first anchor goes to the chapter entry,
   volume 1 included (owner, 2026-12-03, after 5a's dev run).
7. §4: a chapter between two adjacent held volumes is scored against both at
   placement time and joins the higher; its volume hint breaks a tie, and the
   earlier wins only when neither can be scored (controller's call, builder
   check). Open for the owner before 5e (O765): a scored tie with no hint, which
   5a's harness gave to the earlier volume, and a chapter scored against only
   one of the two, which it sent by its hint, then to the earlier. *Moot: no
   chapter is placed by number (owner, 2026-12-13, O765).*
8. §4: placement by number ships in 5e only if 5a's line 6 passes a bar of its
   own; if it fails, a chapter the pages do not place goes to the entry
   (controller's call, builder check). *Line 6 failed, and the owner ruled on
   2026-12-13 that no chapter is placed by number (O765).*
9. §4: with matching off, a `vN cM` chapter joins held volume N by its name, as
   on main, and every other chapter goes to the entry, save an extra, range or
   numberless chapter, which goes where §6 lists it (controller's call, builder
   check).
10. §4: a chapter held by hand keeps its series and is placed inside it.
    *Since content matching PR 5e-1, one in a chapter entry an admin gave a
    series stays in that entry (controller's ruling, 2026-12-13; §4 "Hand
    wins").*
11. §4: a title with no chapter inside a held volume, in its own directory or in
    one its copies link it to, is linked by a rule giving its folder a literal
    series.
12. §5: in the entry a chapter number is read once across directories.
13. §6: neither the entry nor an extra's item stands as the series cover while a
    volume can.
14. §6: an extra with no chapter of its directory below it goes right before the
    volume holding its nearest chapter above.
15. §8: a series that comes back sorts by the later of when its next item
    arrived and the reader's last read in the series.
16. §9: every placement, by pages or by number, has Split (controller's call,
    builder check), and a split chapter is never placed in that volume again, by
    its number either. *No chapter is placed by number (O765); Split is
    5e-3's.*
17. §9: an admin can put a chapter into a volume by hand, kept by the chapter's
    digest and winning over pages and numbers (controller's call, builder
    check).
18. Delivery: five PRs in this order; `Manga/Chapters` stays out of the NAS
    library until 5e, and the owner's move of Titletree into its own directory
    waits for 5e too. *5e is three PRs, and `Manga/Chapters`, `Manga/Extras`
    and the Titletree directory wait for 5e-3 (owner, 2026-12-13).*

## Conflicts with earlier rulings

1. **Parent design §4, last bullet** (`:211-216`; the controller's reading of
   ruling 3, approved with the parent design on 2026-11-16): "Content is what
   says a chapter is in no volume", since "past the last volume" cannot be read
   from numbers. Approach B (owner, 2026-12-02) lets a chapter's number place it
   between two anchors the pages set. B came later and was chosen knowing this,
   so it governs PR 5; the bullet should not be applied to it. B changes no
   score or bar, so the rulings that names only break ties (2026-11-15) and
   never boost a score (2026-11-16) stand: numbers act only where content left a
   chapter unplaced, which the parent's own "when content has nothing"
   (`:205-210`) allows. *Moot since O765: no chapter is placed by number
   (owner, 2026-12-13), so content alone says a chapter is in no volume, as the
   parent's bullet has it.*
2. **Copies design §1** (`:84-88`; approved 2026-11-22, not merged): within one
   series, volume and key, the entries with a chapter number together form one
   copy of that volume. §1 here makes a chapter's volume number a hint only, so
   from 5c a `Vol.N Ch.M` file no longer groups with volume N by its name in a
   library with matching on. Where volume N is held and the pages agree, or
   matching is off, the file joins volume N but is never the copy shown: that is
   always the volume's own file (owner, 2026-12-02: "volumes will be had where
   volumes are available"; §4). Under the volume file's key it is a spare, where
   the copies design would rank a copy made of chapters against that file by
   page height (`:122-130`). Where volume N is not held, the file goes to the
   chapter entry instead of making volume N's work, as
   `Kaguya-sama wo Kataritai - v01 c001.cbz` does today (R1 case b), and
   derive's `Chaptered - v03 - c9` fixtures change (`derive/tests.rs:41-42`).
   The copies PR should merge as designed; 5c then changes this behaviour, and a
   series with no volume held shows one chapter entry (§6).
3. **Overlapping-libraries design, decision 4, and §1's first bullet and Move
   sentence** (`2026-11-02-overlapping-libraries-design.md:30-35`,
   `:280-282`, `:302-303`): series and editions are joined across all
   libraries, a library "no longer decides what a work or a series is", and
   moving a directory to another library "changes who sees it and nothing
   else". The owner's ruling of 2026-12-09 ("a") gives each library its own
   chapter entry for a series, and that of 2026-12-10 ("b") keys an entry by
   the set of libraries reaching its directories, so for chapter entries alone
   none of the three holds. Derive files a loose chapter under the set of
   libraries reaching the directory its member is filed under, read afresh on
   each derive, so any action that changes that set re-files the chapter into
   another entry on the derive after it. Such actions include a Move; a link
   or an unlink of the directory, by "Remove from this library" or by removing
   a library that reaches it; adding or removing a directory nested inside
   another library's directory, which takes the files under it and, when
   removed, hands them back to the outer directory (overlapping-libraries §4's
   hand-back); and an edit of an outer directory's excludes that changes what
   it reaches. An exclude edit runs no derive, so its re-filing waits for the
   next derive, and meanwhile a library can see an entry narrowed (O835). Any
   such re-filing can leave two things on the old entry: places anchored on
   the chapters that leave (O801), and, where those chapters are all of one
   edition key there, that edition, kept on the row, so a library of their new
   set can list the row under a title naming chapters it cannot see (O243's
   shape (c); O835). Where a library is deleted, its id stays in its entries'
   addresses, which no entry stands at again, so such a row is found only by
   its files (O837). *Since content matching PR 5d, a place or a note on a
   chapter that leaves follows its page to the entry the chapter joins, and
   one that cannot follow waits on the old entry, counted in the derive's
   report; the edition goes where each of its files went to another work as
   a member under its key (O243, O835).* Series, volumes, editions and copies
   are still joined across libraries. The same rulings turned §6's "one per
   series" into one per series per set of reaching libraries; on 2026-12-10
   the owner replaced 2026-12-09's answer, the lowest-id library linked to the
   directory, with the set.
4. **Copies design §5** (`2026-11-22-content-matching-copies-design.md`): for a
   volume's copies, a copy that some library reaching it would lose as a spare,
   or that a library with `each_copy_an_edition` on reaches, becomes an edition
   of its own (`<key>-N`). For a chapter's copies, an edition of one chapter
   would cut the chapter edition's reading sequence, so 5e-2 leaves any such
   copy shown as a member beside the chosen copy in chapter entries and volume
   chapter editions alike (owner, 2026-12-15; §5, `O912`). *Since 2026-12-20,
   in a volume's chapter edition, a copy a library with the switch on reaches
   is an edition of its own, as copies design §5 has it; one a library would
   only lose as a spare stays shown beside the chosen copy there too (owner,
   2026-12-22; §5, `O768`). One that a library with the switch on and another
   with it off both reach stays there too where the second would lose the
   chapter (controller's call, 2026-12-22; §5).*

Checked, with no conflict: scanner spec §7
(`2026-08-14-library-scanner-design.md:282-291`) was already reversed by the
parent (`:256-259`), and 5c renames the test that still carries its words. O340
and the 2026-11-17 ruling gate automatic placement on 5a. O392 narrows for
chapters by §3's re-check. O189 narrows when `attach-chapters` goes. O49 stays
open; 5a's parser list shows any name it touches. No row, open or closed, rules
on when `completed_at` is written or which works Continue lists; the closed
Continue rows (O285, O288, O301, O303, O304, O417) settle its layout.

## Open questions for the owner

None left. The owner answered all three on 2026-12-02 at about 13:15Z, and
"Rulings and calls" records the answers:

- Titletree's edition key and directory: §2's last bullet, §4's "Into a volume",
  §5, and the Delivery note on the move.
- An extra or numberless chapter that no volume's pages take: §6, §4 step 5, and
  §1's chapter range, whose call was revised to follow this answer.
- Continue after finishing a volume whose next volume is already held: §8, goal
  6 and 5d.

