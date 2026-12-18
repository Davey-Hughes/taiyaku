# Spread detection for CBZ and CBR at the scan

## Intent and why

A scan flags joined spreads only on a PDF edition. A double-page image in a
CBZ or CBR that never went through `taiyaku align` is therefore one ordinary
page: in two-page mode it is paired with a neighbour, or stands alone in half
the window, fetched at the half-width size. `berserk-v01` (219 pages) holds
nine such images, all 3620 × 2560 among pages of 1810 × 2560.

The scan will read each archive page's size and flag its spreads, as it does a
PDF's. Approved by the owner on 2026-12-15.

## Rulings this reverses

- Content matching, volume joins, decision 10 (2026-11-19): a scan writes no
  spread flags, since they shift saved positions. A position and a note have
  since been anchored to their page (O244), so a flag no longer moves them.
- PDF reading, D6 (2026-12-09): spread flags for PDF editions only.

## Goals

- The scan that admits a CBZ or CBR flags its spreads, before anyone reads it.
- An archive already in the library is read again at the next scan, and takes the
  flags where it holds no spread flag.
- An edition of chapter files that grows flags each new file, and the flags it
  holds stay on their own pages.
- Nothing a person made is lost: places, notes, finished marks and hand-made
  alignments stand as they were.

## Non-goals

- Directories of loose images. A walk counts them without opening a page.
  They get an open item of their own.
- Alignment runs that name half a page (O395 stays open, narrowed).
- A web or iOS change. Both draw a flagged page already.

## Design

1. **Sizes are read with the count.** `taiyaku-read` gives each page's drawn
   size from its image header, turned by its EXIF orientation, through the
   header reader `median_page_height` uses. A page whose header does not read
   has no size: it is never a spread and takes no part in the baseline.
2. **The rule is `taiyaku_core::spread_flags`, over one file's pages**, as for
   a PDF. The result goes in `scan_entry.layout`. No migration.
3. **The zip and RAR reader signatures change**, so the next scan counts every
   archive once more. No cached page, cover or `ETag` is named by either.
4. **A read the system fails costs the sizes, never the count.** The file keeps
   its page count, and the next scan reads it again.
5. **A spread flag belongs to the file it was measured on.** A file holding no
   spread flag takes the scan's, and one holding some keeps them. Its flags move
   with it when files are added, removed or reordered before it. A file whose
   bytes change where it stands, with the same page count, is still the same
   file, unless the work already held the new bytes as another file or the old
   bytes still stand elsewhere in the library. A work
   otherwise unchanged is rewritten when an edition is due flags, and is left
   alone, with no write lock, once it has them (O272).
6. **A whole page that becomes a spread keeps what stood on it.** A place or a
   note on it goes to the spread's first slot; a note is not stale, and its
   region, drawn over the whole image, is unchanged. A volume finished on that
   page stays finished.
7. **Alignments keep pairing the same pages.** A solver's alignment is cut where
   one side's page is a spread and the other's is not. Where the new flags would
   stop a hand-made alignment from reading, or pair any page with another than
   before, they are withheld from the two editions it names. So are they for a
   solver's alignment that cannot be cut, as one naming half a page.
8. **A fold carries the same things across.** A whole-page place or note lands
   on the twin's spread, where today the fold refuses, in both full folds and
   single-edition moves (`move_edition`). An alignment is carried while it reads
   and still pairs the same pages, as in item 7 — and, between works of opposite
   reading directions, while every paired slot that already named a half keeps
   its halves and no new half pair is introduced except from a whole-page pair.

## Approaches

- **At the scan (chosen).** Works with matching off and from the command line,
  and the flags are there at the first open. Costs one header read per page.
- **In the web reader, from the loaded image.** Rejected: pages regroup after
  loading, and iOS and the filmstrip (O144) stay wrong.
- **From stored fingerprints.** Rejected: no extra reading, but the flags come
  after the background pass, and never where matching is off.

## Known limits

- A solver's alignment from a `taiyaku.json` that lists no spreads is cut for
  good where only one side's sizes have been read. A spread both sides share is
  then left unpaired until `taiyaku align` runs again. A pair the match pass
  joined is solved again at every derive, and does not have this.
- Whether a changed file is a repack is judged from what the store last read of
  the library. A file that traded places with one in a paused directory, or one
  not walked in that scan, can keep the other's flags; so can one whose old
  file moved to where no work reads it, or is not hashed yet when an early pass
  writes the work. A repack takes its scan's where an entry still lists the old
  bytes.
- A credit flag is still kept by page number when an edition's files change, as
  today; only spread flags move with their file.
- A pairing break a reader set with `b` is kept by slot in that browser, so
  one set past a newly flagged page moves by one slot for each.
- A `taiyaku.json` that clears a file's spreads gets the scan's back at the next
  scan: an empty set cannot say who emptied it.
- The match pass measures pages with their flat border cut off, and the scan
  does not, so the two can disagree about a page. Decision 7 covers it.
- A CBR's pages are decoded whole to be measured, so counting one reads it all.

## Measured before the design (2026-12-15)

A script with the same rule, over the 3,337 zips of the local test library:
6,506 of 215,199 pages flagged, in 1,303 archives, in 129 s on a local disk.
The NAS was not measured.

## Left to the builder

Helper names not given in the plan, and where each test helper lives.
