# Content matching PR 5a: the chapters test

2026-12-02. For the owner's review. The short design that `2026-12-02-content-matching-chapters-design.md` ("PR 5a: measure first") asks for, in the shape of `2026-11-18-content-matching-volume-test-design.md`. No product change. NAS figures come from a read-only listing taken on 2026-12-02; "§N" is a section of the PR 5 design.

## Why

PR 5 puts a loose chapter into a volume when its pages match (an anchor), fills the gaps between anchors by chapter number (approach B), and treats two chapters of one number whose pages match as copies, which can also join two folders into one series. No rule for chapters has passed a test yet. PR 1's chapter rule found no bar, and PR 1 set its chapter-in-volume line of 0.6102 after reading the dev scores. This measurement sets each bar on series already scored, freezes it, and tests it on series whose chapters no measurement has scored, but for ten the 2026-08-13 credit survey aligned. 5b to 5e are built on the result.

## Goals

- Decide whether 5e may apply each of three things automatically, and at what bar: the chapter-in-volume rule, the copy rule, and approach B's placement by number.
- Give 5b the lookup figures it needs to choose how §3's re-check runs, and 5c a list of every name read as §1 reads it.

## Non-goals

- No product change. No new score: C and V as PR 1 defined them.
- No names or solver verdict rescue a pair. The copy rule's number check is part of the rule (§3), not a rescue.
- No comics, no links between an omnibus and its volumes (O339), and nothing from `Manga/Extras`.
- No cost figures. The run logs its durations; 5b measures the pass.

## Anti-goals

- A bar chosen or moved after any held-out file has been fingerprinted.
- A held-out series dropped, or a hard wrong pair left out, after its pages have been scored.

## Approaches

1. **Extend the harness (chosen).** Add a `chapter_test` module beside `volume_test`. The harness already fingerprints, scores, freezes a bar with proof of order, and puts pairs to the owner on sheets.
2. **Derive every bar from PR 1's `scores.tsv`, as the volume test did.** Rejected: PR 1 scored a chapter only against its neighbouring volumes and three leaders. Lines 2, 3 and 6 need pairs it never scored.
3. **Measure from the pairs 5b stores.** Rejected: 5b keeps nothing under its floor and scores only what the lookup offers, so the hardest wrong pairs would never be scored.

## Design

### The material

**Dev** has three parts. First, every manga member PR 1 scored, from both of its splits, with PR 1's truth and the owner's verdicts (`manifest.json`, unchanged). The volumes of Chainsaw Man and Dandadan are the exception: they move to held out with their series. Second, the volumes O340 scored of Hunter × Hunter, Parasyte and Yu Yu Hakusho, which have no chapters. Third, Titletree's `MarshFen (EN)/Miss Kobayashi's Dragon Maid`: 58 chapters, 142 to 195. That folder cannot be held out, because PR 1 scored its series' alt chapters as dev and set its chapter-in-volume line from a Kobayashi pair. In dev it gives the only copies: 21 whole numbers, plus 152.5, that it shares with PR 1's alt chapters c142 to c162.

**Held out: 1,254 chapters, the owner confirms.** No measurement has scored a chapter of any series below, but for ten the 2026-08-13 credit survey aligned. "Own-volume pairs" is chapters times the series' volume members in every edition.

| Series | Chapters: folder, files, numbers | Volumes held | Own-volume pairs | Copies by name | Lines |
| --- | --- | --- | --- | --- | --- |
| Chainsaw Man | Titletree `Mossyharbour (EN)/Chainsaw Man`: 57, 176–232 | v01–v20; Digital Colored Comics, 11 | 1,767 | 0 | 1, 2, 6 |
| Dandadan | Titletree `Mossyharbour (EN)/Dandadan`: 168, 0–246, 21 fractional, 2 with no number | v01–v17 | 2,856 | 0 | 1, 2, 4, 6 |
| RuriDragon | Titletree `Cuvra (EN)/RuriDragon`: 156, 63 numbers 0–51, 11 fractional; 24 VIZ names give a volume | v01–v03; raw v01–v03, v05 | 1,092 | 136, in one folder | 1–4, 6 |
| Tongari Boushi no Atelier | `Chapters/Tongari Boushi no Atelier`: 14, c082–c095; Titletree `Cuvra (EN)/Witch Hat Atelier`: 11, 96–99 | v01–v14; raw v01–v13, v16 | 700 | 11, in one folder | 1–3, 6 |
| Sousou no Frieren | `Chapters/Sousou no Frieren`: 10, c138–c147; `Chapters/Sousou no Frieren - Alt Translated`: 146, c001–c140, 6 fractional; Titletree `Mossyharbour (EN)/Sousou No Frieren`: 30, 118–147 | v01–v14 | 2,604 | 36, across three folders | 1–4, 6 |
| Spy × Family | `Chapters/Spy × Family`: 24, c098.1–c125, 9 fractional; Titletree `Mossyharbour (EN)/Spy X Family`: 138, 90–136 and 91 fractional from 0.1 | v01–v15 | 2,430 | 15; and 8 of one fractional number | 1–4, 6 |
| Grand Blue Dreaming | `Chapters/Grand Blue Dreaming`: 20, c086–c100 and five marked `_extra` | v01–v21 | 420 | 0 | 1, 2, 4, 6 |
| Maoujou de Oyasumi | `Chapters/Maoujou de Oyasumi - Alt Translated`: 56, c378–c432, one c399.5 | v01–v30 | 1,680 | 0 | 1, 2, 4, 6 |
| Ore dake Level Up na Ken | `Chapters/Ore dake Level Up na Ken  - Alt Translated` (two spaces): 200, c001–c200, long web strips | v01–v13; Side Stories v14–v15 | 3,000 | 0 | 1, 2, 6 |
| Iruru wa Koi toka Wakarimasen! | Titletree `MarshFen (EN)/Kobayashi-san Chi no Maid Dragon - Iruru wa Koi toka Wakarimasen!`: 18, `Vol.1`–`Vol.2`, 1–17 and 9.5 | none | 0 | 0 | 2, 4 |
| Kaguya-sama wo Kataritai | `Chapters/Kaguya-sama wo Kataritai - Alt Translated`: 206, `v01 c001`–`v08 c194.6`, 14 fractional | none | 0 | 0 | 2, 4 |

Lines 5 and 7 take every series, and any series can add to line 4 through chapters under 8 slots. A copy by name is a pair of one series and one whole number: line 3's positives. Line 1's positives are the chapters the truth puts inside a held volume. Line 2 takes the chapters it puts in none: past the last held volume, in a volume not held (RuriDragon has no raw v04), or in a series with no volume held. Iruru's 18 and Kataritai's 206 are all line 2's. The split of the rest is known only once the truth is set.

**Disclosed earlier reads.** Chainsaw Man's and Dandadan's volumes were PR 1 dev members: other series' chapters were scored against them, never their own. Tongari's and RuriDragon's volumes were O340's test series, scored on V, with O340's disclosures (Tongari's early alignment work, RuriDragon's repacked Japanese volumes). The pre-registration and the result say so, and the report gives these four series on lines of their own. The 2026-08-13 credit survey also aligned Sousou no Frieren's alt c001 to c007 and Ore dake's c001 to c003 against their series' v01.

**The copy.** 5a copies into `~/temp/manga-test`, read-only, what the held-out series need and the test library lacks:

- the eight `Manga/Chapters` folders it lacks, into `Chapters/` under their NAS names: Grand Blue Dreaming, Kaguya-sama wo Kataritai, Maoujou de Oyasumi, Ore dake Level Up na Ken, both Sousou no Frieren, Spy × Family, Tongari Boushi no Atelier;
- `Chapters/Titletree/`, both `mangas/` and `thumbnails/`, into a directory of its own, `manga-test/Titletree/`, as the owner will move it (§2). `thumbnails/` (2 MiB) comes too, so 5c can check that §2 passes over it;
- five `Manga/Volumes` folders into `Volumes/`: Sousou no Frieren, Spy × Family, Grand Blue Dreaming, Maoujou de Oyasumi, Ore dake Level Up na Ken.

By `du` on the NAS that is 1,418 files and 29,800 MiB: 9,145 in the Chapters folders, 3,721 in Titletree and 16,934 in the volumes. Every member under `Titletree/` takes one edition key, `en-web` (§2's suggestion), whatever its source. Read-only means the NAS runs `find`, `stat` and `du`, and rsync only as the sending side, from a listing taken first. Each copied directory's sorted list of paths and sizes must equal the NAS listing's. The isolation proof lists every source file's size, modification time and change time before the copy and again after it, and every file listed before must read the same after. A file Titletree downloads in between is reported and not copied. Locally, `find -newer` lists writes only in the copied directories and their parents.

### Truth

- **Dev** keeps PR 1's truth and verdicts. The Titletree Kobayashi folder takes its truth as held-out chapters do. Its volume names point at v16 to v19; the test library holds raw v16 and v17, whose contents pages PR 1 transcribed, and English v01 to v16.
- **A name that gives a volume** sets the truth where the contents page agrees or no page was transcribed: MarshFen `Vol.16 Ch.142` and VIZ `Chapter 8 - Volume 2`, as PR 1 took `v16 c152`. A disagreement goes on the owner's sheet. A volume past the last held one puts the chapter after it (`Vol.18`, with v17 the last held), and a volume not held but with later ones held puts it in no held volume. In a series with no volume held, every chapter is in no held volume, whatever its name says.
- **Printed contents pages**, as PR 1 took them (`docs/notes.md:27774-27785`). For each held-out series, the first 12 pages of each held volume are extracted, starting from the last held volume and going back until the lowest whole chapter number in the series' folders is covered. The English volume is transcribed; a raw one only where no English volume of that number is held (RuriDragon raw v05, Tongari raw v16). The owner confirms or corrects every range on a sheet, as in PR 1's Task 3. A whole number inside a range is in that volume; one past the last held volume's range is after it. Fractional and zero chapters stay unlabelled, as in PR 1.
- **Titletree chapters** whose names give no volume take their truth from those contents pages by their whole numbers, like any folder's. This covers Mossyharbour's files and Cuvra's MangaPlus, Official, Unknown, K Manga, Umlix and Thistlescans files. A source that numbers differently from print shows up where its pages are put to the owner.
- **Where neither exists**, the chapter stays unlabelled against its series' volumes. That happens when a held volume has no contents page in its first 12 pages, or when no transcribed range covers a number below the last held volume. Every unlabelled pair at or above a bar, and every unlabelled chapter placed by number (line 6), goes to the owner.
- **Copies (line 3).** Two chapters are copies by name when they are in one series by folder and read one whole number from 1 up with the same extra mark. The table's series key decides the series, so Titletree's `Spy X Family` and `Spy × Family` share one. One series and one fractional or zero number is unlabelled, since sources number extras their own way. One number in two series is a wrong pair. Two numbers in one series are different chapters: reported, but refused by the number check.
- **The owner's rounds**, as in PR 1 (`docs/notes.md:27963-27979`). A round holds at most 40 pairs. "Can't tell" and no answer count as different. A labelled negative is relabelled only on "same drawings", and every relabel is counted. A held-out pass that needs a relabel is reported as "passes after N relabels".

### What is scored

Every pair is scored once on C, PR 1's containment score, with the side with fewer slots as A; V is reported beside it. A pair is held out when either member is (PR 1).

- **Own volumes:** each chapter, chapter range and numberless chapter against every volume, pack and omnibus of its own series in every edition, and against its three lookup leaders.
- **Every volume:** each chapter the truth puts in no held volume, against every volume, pack and omnibus in the material.
- **Chapter against chapter:** every two chapters that read one number and one extra mark, of any series; and every two chapters of one series.

Before the freeze, the lookup index holds dev members only. The held-out run's index holds every member.

### Each line's bar and pass rule

The gap is PR 1's 0.15 (`rule.rs`). A bar above 1 means no bar fits, and then the rule fails. A line passes only if it passes on both dev and held out. Lines 4, 5 and 7 are reported and have no bar; what each reports is fixed now.

- **Lines 1 and 2: the chapter-in-volume rule.** It covers pairs whose A is a chapter, chapter range or numberless chapter of 8 slots or more, and whose B is a volume, pack or omnibus. Its bar is the highest C of any dev negative it covers, plus the gap. The negatives are `ChapterNotIn`, `OtherSeries` and `CoverStories`, after the dev rounds. The rule is applied with §4's choice: a chapter anchors in its highest-C member when that score reaches the bar. Line 1 fails on a chapter anchored outside its volume, or whose top score is shared by a right member and a wrong one. A wrong pair at or above the bar that the chapter's own volume outscores is reported, not failed. Line 2 fails on any pair at or above the bar. An anchor the truth does not label goes to the owner, and "not inside" fails. The rule passes when both lines pass, and is untested if held out has no negative.
- **Line 3: the copy rule.** It covers two chapters of 8 slots or more. The number check passes two chapters that read one number and one extra mark; a chapter range or a numberless chapter never passes it, and `c089` and `c089_extra` differ. The bar is the highest C of any dev pair that passes the number check and is not a copy, plus the gap. Two folders are one series when pairs at or above the bar cover copies of at least two different numbers; that count is frozen with the bar. The rule fails on a wrong pair that passes the number check at or above the bar, or on a link between two series' folders. An unlabelled pair at or above the bar goes to the owner. The rule is untested if held out has no wrong pair that passes the number check. The report also lists every copy below the bar, and the highest pair of two numbers in one series scored on pages alone. On such pairs PR 1 reached C 0.8667 on dev and V 1.0 held out (`docs/notes.md:28135-28140`, `:28313-28319`). By their names, dev holds no two different chapters of one series with one number, so this bar will most likely come from other series' chapters. The rule then rests on the number check, as §3 intends.
- **Line 4: short chapters, extras, ranges and numberless chapters.** Each is listed with its best pair, whether that pair reaches the chapter-in-volume bar, its truth, and where §4 step 5 sends it. A chapter under 8 slots is never automatic. An extra or range of 8 slots or more is judged under lines 1, 2 and 6 like any chapter, and is listed there on a line of its own.
- **Line 5: the lookup.** When the chapter asks: of the chapters of 8 slots or more inside a held volume, how many have such a volume among their three leaders. That is PR 1's P2, read against its 90%. When the volume asks: for each held volume, where each chapter its truth puts in it ranks among the volume's leaders, beside how many chapter files it holds. 5b chooses from these which side asks in §3's re-check.
- **Line 6: approach B.** The harness places each folder's chapters by §4 steps 1 to 6; a Titletree title folder counts as one folder. Anchors use the frozen chapter-in-volume bar (step 1), and step 2 uses the frozen copy rule. In step 4 a volume's score is the chapter's best over that volume's editions, and a chapter under 8 slots counts as unscored. The line's own bar: no chapter placed by number (steps 3 and 4) may land in a volume its truth puts it outside, so one misplacement fails the line. When an unlabelled chapter is placed by number, the owner judges that placement. The line is untested if held out places no chapter by number, or if the chapter-in-volume rule has no bar. The report gives, for each held volume and folder: the number of its last anchor and of its last chapter, the chapters placed by number and how many landed right, and step 4's chapters on their own.
- **Line 7: the parser.** Every member's name is listed with §1's reading by the harness (number, extra mark, chapter range, volume hint, no number), beside main's `chapter_number` and `volume_number_marked`, with differences marked. The list is committed as `chapter_test/names.tsv`. The listing shows one extra mark, `extra` joined to the number (`c065_extra`), so 5a reads that mark alone; a word in a chapter's title marks nothing. The owner reads the marked lines with the truth sheet and may add words before the freeze. 5c ports the reading and tests it against this list.

### Order and proof

1. The copy, and its isolation proof.
2. Names and truth. The truth sheet decodes the first 12 pages of some held-out volumes into images to transcribe. Nothing held out is fingerprinted or scored, and the pre-registration says so. The truth is committed before any fingerprint.
3. The dev run, in a new fingerprint cache. It opens with a control: ten pairs PR 1 scored are fingerprinted again in a cache of their own and must reproduce PR 1's slots, long-paired slots, runs and verdict, or the run stops. Then come the owner's dev rounds.
4. The freeze. The harness computes the bars into `chapter_test/bars.json`, with the sha256 of the members, the pairs, `names.tsv` and the dev scores. One commit holds that file and the pre-registration in `docs/notes.md`. Its author time goes into the evidence directory at once, because a rebase rewrites committer times (O340's result).
5. The held-out run. It refuses to start on an uncommitted change; on a commit touching `crates/` since the freeze, other than the owner's verdicts; on a `bars.json` the dev scores do not derive; and on a cache entry for any held-out member. Its log shows held-out cache hits: 0.
6. The owner's held-out rounds, then the result.

### What each result decides

As the PR 5 design states it: a rule that passes may apply automatically from 5e on. If the chapter-in-volume rule fails, anchors stay suggestions and placement comes back to the owner before 5e is planned. If the copy rule fails, chapters with one number are all shown (controller's call 3) and copies link no series. If line 6 fails, 5e places no chapter by number: a chapter the pages do not place goes to the chapter entry, as under approach A, and the owner is told (§4). No bar moves after a held-out score.

### What the PR delivers

The `chapter_test` module under `crates/taiyaku-cli/src/match_experiment/`, with its `members.json`, `names.tsv`, `control_pairs.json` and `verdicts.json`, and the frozen `bars.json`. PR 1's `bars.json` and `manifest.json` and O340's `volume_test/bar.json` sit beside it, unchanged. The result goes in `docs/notes.md` and its rows in `docs/status.md`.

## Left to the builder

- The report's layout, and the evidence file names under `.superpowers/sdd/content-chapters-test-evidence/`.
- The ten control pairs, by the rule the plan gives.
- How the harness writes §1's reading, within what the plan's tests fix.

## For the owner to confirm

Confirmed by the owner on 2026-12-02, with the plan (the held-out list, the Kobayashi folder in dev, the truth sources and the three values; the web-strip point was told to the owner alongside).

- The held-out list, and the Titletree Kobayashi folder in dev.
- Ore dake Level Up na Ken's alt chapters are long web strips, so their pages may not line up with the printed volumes at all. They stay in as a test of false anchors, reported on their own line.
- Two folders join on copies of at least two different numbers.
- `extra` joined to the number is the only extra mark.
- `thumbnails/` is copied with Titletree.

## Checked against earlier rulings

The pre-flight grep of `docs/status.md`, open and closed rows, found no conflict. O340 holds chapter matches as suggestions until a rule passes, and this is that test. O338 stays open and unchanged, since 5a changes no product. O336 is closed and concerns paused directories, which 5a does not touch. O49 stays open: no name in the 2026-12-02 listing has two separators after a marker, and line 7 would show one. No closed row rules on measuring chapters, on chapter numbers or on Titletree.
