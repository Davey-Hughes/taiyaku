# Print fix: strips and framing (O776, with O778)

2026-12-06. Status: draft for the owner's review. Ledger:
`.superpowers/sdd/2026-12-06-o776-print-fix/` in the main checkout (owner rulings in
`progress.md`, the code map in `recon.md`).

## Why

The owner wants Manga/Chapters and Manga/Raw off Komga and onto the NAS taiyaku, each
chapter and raw shown beside the English volumes it belongs to. Content matching does
that by comparing page prints. On 2026-12-05 the O767 investigation found three kinds
of copy whose prints never match their volumes, each refused by the solver at a
separation of 0.090 to 0.098, under `MIN_SEPARATION` 0.10, so C is 0:

- **Framing.** Frieren's alt chapters against VIZ's volumes: VIZ trims 111 px off each
  side of every page, and the shift breaks the 16x16 hash.
- **Tighter crop.** RuriDragon's MANGA Plus copies against the Official ones: same art
  and lettering, cropped closer.
- **Strips.** Mossyharbour's archives slice each page into 2228x1500 bands; each band
  reads as a spread and is cut in half, so no slot is a page.

On those pairs alone, a strict strip join and a per-page ink box recovered every pair,
and the highest C of 12 hard wrong pairs stayed 0 (`docs/notes.md`, "Why the prints
miss: the O767 investigation"). The frozen bars were all set on today's print, so no
rule may use a new one until it has been measured on material no test has scored
(O776).

O778 rides along: a library change that makes two loose chapters of one number share
a library for the first time makes neither due, so their pair is never scored.

## Goals

1. A print that matches all three kinds of copy and lets no wrong pair reach any bar.
2. Evidence before use: one run on new material, with the variant, the bars and a
   prediction committed first.
3. A deployed print change re-scores what it changes: chapters already do this; volumes
   must too.
4. O778 closed.

## Non-goals

- The lookup's twin votes (RuriDragon's 70 held-out misses): a lookup problem, not a
  print one; 5b changed the lookup.
- Dandadan's and Maoujou's unexplained misses: the measurement reports them, nothing
  more.
- Page-by-page reader alignment for strip archives (below).
- The pack seam finder: its own lane, whose one-time Kobayashi run waits for this
  lane's print.

## Anti-goals

- A wrong automatic join in the live library.
- Opening the new material, beyond file names and image sizes, before the prediction is
  committed; or running it twice.
- A re-print that undoes an admin's Split.

## Constraints

- **One print.** `crates/taiyaku-serve/src/fingerprint.rs` is the only implementation;
  the CLI re-exports it. `PRINT_FIXTURE` pins 26 records, asserted by three tests.
  `VERSION` covers the algorithm and `encode`'s layout.
- **One stored record per archive entry.** The stored page count must equal the scan's,
  or the file is due on every pass (`lib/fingerprints.rs:95-109`). Derive refuses a
  join whose page counts differ from the pair's (`lib/derive/joins.rs:1115-1118`), and
  a paired run pairs equal page counts (`taiyaku-core/src/lib.rs:112`).
- **One page in memory.** The server's walk decodes one page at a time; the file's
  border comes from a sample, the first page and every count/12th
  (`fingerprint.rs:97-102`).
  *Corrected 2026-12-11, a departure PR 2's pre-flight accepted on 2026-12-10: PR 1
  chose C′, whose strip join needs every part of a run at once, so while a run joins,
  its decoded parts and the joined page are held together, under the large-page lock
  whenever the run's largest part is a large page; a page in no run is still decoded
  alone (`docs/notes.md`, "Print fix PR 2: the server change (2026-12-11)", "What
  ships").*
  *Corrected 2026-12-12 again, for O857: a run joins only up to 2^26 px
  (`fingerprint::STRIP_RUN_PIXELS`), and holds the large-page lock by what its parts
  and joined page decode to, from before its first part decodes until the joined page
  is described (`docs/notes.md`, "O857: a strip run's bound (2026-12-12)").*
- **History.** Per-page cropping was measured twice and made pairs worse
  (`notes.md:872-879`, `:1444-1450`), which is why `common_border`'s comment
  rejects it. Those were slot and run counts, not V or C, under a crop rule the notes
  do not record.
- **Frozen-bar guards.** A bars file cannot be edited after its one commit, and a run
  refuses a used fp-cache.
- **Volume pairs are never re-scored today.** `content_match` has no version columns;
  a stored pair is skipped and an insert of it does nothing (`lib/matches.rs:307-318`,
  `:381`). Marks record versions and act on none.
- **Deploys.** Every merge to main deploys to the NAS, so the server PR re-prints the
  live library once. PR 1's CLI extrapolation is 4.15 h on all cores (5.40 h at four
  threads) for the 710 GB Manga library (`notes.md:28457`); the server's own rate on
  the NAS is unmeasured.
  *Corrected 2026-12-11: the 4.15 h and the 5.40 h are edition matching's PR 1's
  (`docs/notes.md`, "Edition matching by content: PR 1's measurement (2026-11-16)", "On
  the NAS"), and the server's own rate has been measured on the NAS at its four workers:
  36.72 and 45.78 MB/s on two samples, which bounds the re-print of Manga's Volumes and
  Raw at 4.68 h at the slower rate (`docs/notes.md`, "Print fix PR 2: the server change
  (2026-12-11)", "On the NAS (Task 11)").*
- **Neighbours.** 5c runs beside this lane and shares `lib/chapter_matches.rs`, the
  migration sequence and the docs. Migrations 038 to 040 are claimed, so this lane's
  first is 041; migrations must be contiguous (`SCHEMA_VERSION` counts them), so PR 2
  renumbers at its rebase if those have not merged.
  *Corrected 2026-12-11, a departure PR 2's pre-flight accepted on 2026-12-10: Duet
  PR 2 (#396) took 041 and the corpus-entry fix (#398) 042, so this lane's migration is
  043.*

## Approaches

**Material.** (A) New chapters, of series no test has used, from the sources
that produce each kind of copy. (B) Re-use 5a's material, re-setting the bars on its
dev and checking them on its held out. The owner chose A: 5a's held out has been looked
at, by O767 among others, so a pass on it proves little.

**Print.** (A) Strip join plus a per-page ink box, as O767 tried: the best result on a
dozen pairs, against the code's own history. (B) Strip join plus one ink box per file,
each side the median over the sampled pages: one crop for every page of a file, as
`common_border` already does for flat borders; untested. (C) Strip join only: fixes
strips and nothing else. An 8x8 hash grid was rejected by O767 (a wrong pair reached C
0.389). Chosen, on the owner's word ("do your pick"): build A and B side by side, both
with the strip join, and let the already-scored material choose. C is measured too, as
the fallback if A and B both lose pairs today's print finds (my call: the join is
shared, so C costs one more run).

**Shipping.** One PR holding both the evidence and the product change, or two: a
measurement in the CLI with no product change, then the server change. Chosen: two, as
PR 1, O340 and 5a went.

## The print variants

**Strict strip join.** Inside one archive, a run of images of equal width, each as tall
as the first except the last, which is shorter, where the first is wider than tall,
becomes one page. O767's looser rule joined Go-Toubun v04's spreads; this one left v04
at 194 slots. The ink box is measured after the join.

**Variant A, per-page ink box.** Each page is cropped to the rows and columns where at
least 1% of pixels are below 128, in place of the file's flat border.

**Variant B, per-file ink box.** The ink box of each sampled page, then each side's
median, without `symmetric`'s evening of opposite sides, since an ink box can sit off
centre. Every page of the file takes that crop. Computing it from the same sample the
server reads keeps the measured print the shipped one. Where a sampled entry falls
inside a strip run, the sample reads the whole run and measures the joined page (my
call): a run is one page, so the server still holds one page's pixels at a time, and
the CLI copies the same rule.

**Variant C, strip join only.** Today's print, with the join.
*Revised once, 2026-12-09, by the owner's ruling: C was not eligible, and C′, named `c2`,
a tightened strip join with today's flat border, took its place; `c` is refused. The
notes say why and how (`docs/notes.md`, "Print fix PR 1: the measurement (2026-12-09)",
"C, and its one revision").*

The crop changes the widths and heights the print stores, so spread detection moves
with it. The measurement reports every volume's slot count against today's.

## PR 1: the measurement

Command-line tooling only; nothing the server runs changes.

1. **A variant switch** in the one print path, with an fp-cache per variant. The cache
   is keyed today by `CACHE_VERSION`, not `fingerprint::VERSION`, so a variant must
   never read today's cache.
2. **Dev is everything already scored:** PR 1's dev and held out, O340's series, 5a's
   dev and held out, and O767's pairs with its 12 hard wrong pairs. Every line runs
   under today's print first, as a control that must reproduce the recorded figures,
   then under A, B and C.
3. **Bars.** For each line (volume against volume, V 0.87; chapter in volume, 0.9;
   copy, 0.5667; pack, 0.4957) and each variant: if no wrong pair reaches today's bar,
   the bar stays. Otherwise it is set again the way that line first set it, the highest
   wrong pair plus the line's recorded gap.
4. **Choice, fixed before the dev run** (my call):
   - A variant is eligible only if, on every line, it brings at least as many true
     pairs to that line's bar as today's print does. The volume line matters most: a
     loss there would take apart joins readers already see.
   - Of the eligible variants, the one that brings more of 5a's chapters to C 0.9
     against a volume holding them wins. That count reads the print alone; line 5's
     P2 also reads the lookup, whose twin votes have nothing to do with the print.
   - B wins a tie or a difference under 5 points, since the history favours one crop
     per file. C wins only if neither A nor B is eligible.
   - If none is eligible, the lane stops before the held-out run and goes back to the
     owner with the figures.
5. **Freeze.** One commit holds the chosen variant, the bars files and a written
   prediction per line: zero wrong pairs at or above the bar, and an expected share of
   true pairs per kind of copy, taken from dev.
6. **Held out is the new material,** run once:
   - 500 chapters listed in the storage server's Titletree on 2026-12-06 (432, then 68 more
     MANGA Plus and Official copies inside the volumes: Jujutsu Kaisen 243 to 271,
     Akane-banashi 30 to 47): Jujutsu Kaisen 1 to 26
     (Official, TQZ Scans, Jesvoli's Box) and 1 to 7 in Mossyharbour's parts;
     Jujutsu Kaisen 0, 1 to 4; Akane-banashi 1 to 25 (Official, MANGA Plus 1 to 3,
     Mossyharbour) and 228 to 232; Kimetsu no Yaiba 1 to 25 (Official, Buvz); Goblin
     Slayer 1 to 20 (Official, AlmondScans, Mossyharbour); Year One 1 to 20 (Official);
     Kusuriya (Square Enix) 54 to 80; Maomao's Notes 54 to 80. They land under the
     storage server's `Manga/Chapters/Titletree/mangas/`.
   - Jujutsu Kaisen's Japanese volumes 0 to 24, from the owner (left where the
     owner keeps them), and any Japanese volumes of Kimetsu no Yaiba and
     Kusuriya (both versions) that have arrived by staging.
   - Initial D's 11 omnibus volumes against its 48 singles (pack line), and the
     spin-off volumes Kimetsu Gakuen and Goblin Slayer's two side stories as wrong
     volume pairs; on the NAS and never scored.
   - The Legend of Zelda's 10 single volumes against its 5 Legendary Edition
     two-in-ones, on the NAS and never scored.

   Wrong pairs built in: Jujutsu Kaisen 0's chapters 1 to 4 against the main series';
   Year One against Goblin Slayer; Maomao's Notes, a different drawing of the same
   story, against the Square Enix volumes; Akane-banashi 228 to 232 and Kusuriya 70 to
   80, newer than any volume; Zelda's different games by the same artists.
   *Corrected 2026-12-09: Kusuriya's v14, its last volume, holds chapters 69 to 74, so
   only 75 to 80 are newer than any volume (`docs/notes.md`, "Print fix PR 1: the
   measurement (2026-12-09)").*
7. **Truth before scores.** Which volume holds each chapter comes from the volumes'
   page names where they carry it (the Kusuriya volumes name `c069 (v14)`), else from
   their contents pages, transcribed without scoring. The owner rules each ambiguous
   case on its own, with its evidence beside it. Two groups are judged on other lines
   (my call): Jujutsu Kaisen's raw volumes on the volume line, true against the English
   volume of the same number and wrong against its neighbours; Zelda on the pack line,
   with truth from the game titles in the file names (Legendary v03 holds single v03,
   Majora's Mask, and v09, A Link to the Past), since `is_omnibus_name` does not know
   "Legendary Edition" and numbering would mark wrong pairs true.
8. **Pass:** no wrong pair at or above its bar on any line. The share of true pairs is
   reported against the prediction, not judged. A fail stops the lane before any
   product change and goes back to the owner with the figures.

## PR 2: the server change

Built only after PR 1 passes.

- **The print:** the strip join and the chosen variant in `fingerprint.rs`, `VERSION`
  2, `PRINT_FIXTURE` re-pinned with a strip archive and a cropped page.
  *Corrected 2026-12-11, a departure PR 2's pre-flight accepted on 2026-12-10, by Call 2
  of PR 2's plan (`docs/superpowers/plans/2026-12-09-print-fix-2-server.md`):
  `PRINT_FIXTURE` stays as pinned, and a strip fixture, `STRIP_FIXTURE`, is pinned
  beside it. PR 1 chose C′, which has no ink box, so there is no cropped page to pin,
  and C′ prints a file with no strip run as today's print does, which the unchanged
  pins hold; the strip fixture's records were generated by PR 1's measured code before
  it moved.*
- **Strip pages:** a joined page keeps one record per entry, the first holding the print
  and the rest continuation records, so every page-count check holds. A pair of pages
  where one spans several entries is left out of the whole-page runs: a strip archive
  can match, but the reader gets no page-by-page alignment for it.
- **Volumes due again:** read the mark's recorded versions (no migration); add version
  columns to `content_match` (migration 041); read stored pairs of the current versions
  only; and replace a pair's rows of other versions on store, keeping a Split.
  *Corrected 2026-12-11: the migration is 043 (Constraints, "Neighbours").*
- **A re-scored pair under its bar:** a joined pair keeps its row and its join (ruled
  below); an unjoined pair takes the new score.
- **O778:** `chapter_lookup` gains a `libraries` digest of the chapter's library ids
  (in 041), compared outside the anchored exemption. My call over a digest of
  same-number peers, which would run the quadratic search O780 names on every listing:
  a library change is rare, and one extra lookup each time is cheap.
  *Corrected 2026-12-11, a departure PR 2's pre-flight accepted on 2026-12-10, by Call 5
  of PR 2's plan: the column holds the text itself, not a digest of it: the chapter's
  libraries with matching on, as ascending ids joined by commas, which the corpus-entry
  fix's `chapter_entry::address` writes. It is in 043.*
- **Bars** as PR 1 froze them, with the server-bar tests reading the new files.
- **Deploy:** the NAS re-prints every paged file once, then looks up every chapter and
  volume once. The PR body says so, with PR 1's figure.
  *Corrected 2026-12-11: every paged file of a library with matching on; PR 1's figure
  is edition matching's PR 1's, and the PR body gives the server's own bound on the NAS
  too (Constraints, "Deploys").*

## Ruled by the owner

1. **A join holds through a re-print** (2026-12-06). When a re-print re-scores a joined
   volume pair and it falls under 0.87, or under the 0.6 floor where no row would be
   stored, the join holds until an admin splits it: the store keeps a joined pair's row
   whatever the new score. Replacing the old row would otherwise unjoin it, since
   `edition.joined_by` is cleared when its pair row goes. O340 let no wrong pair
   through at 0.87 on today's print, and readers would otherwise see editions come apart
   after a deploy.

## Left to the builder

The continuation record's encoding; how the variant switch is plumbed; fixture
contents; report formats; whether O767's scratch code (`match_experiment/o767.rs`,
uncommitted in the `o767-prints` worktree) is lifted or rewritten. It is a reference,
not product code.

## Rows

O804 to O808 are claimed for rows this lane opens. O776 and O778 close with PR 2.
