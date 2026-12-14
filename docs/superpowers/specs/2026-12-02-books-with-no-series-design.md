# Books with no series: design

2026-12-02. Owner's rulings from the brainstorm of that day; my calls are marked as mine.

## Why

The owner is moving their ebooks from Komga to taiyaku, one library per directory of `media 1/Books` (Game Art & Companions, Light Novels, Literature, Miscellaneous, Poetry, Programming Books, Science & Nonfiction). Light Novels is already live on the NAS. In the rest, most books are not part of any series, yet a scan files every book under a series: today the seeded rule "series from the first directory under the root" makes a library's whole `Literature/` one series, or, with a library per directory, each author a series. The owner's words: "Series in the ebook library should only be actual series." The same holds for manga: a one-shot such as *Look Back* is not a series.

## Goals

1. A book that is not part of a series is a work in no series (a standalone book), with no rule written.
2. A real series is recognised from the directory it sits in, with no rule written.
3. The library page shows standalone books beside series, with their covers, in one of two arrangements the reader chooses.
4. An administrator can override, per book, the series, the volume number, or that the book stands alone.

## Non-goals

- Grouping translations of a book by content (a later brainstorm); hand-written rules still do it (status O296).
- Collections, and every UI follow-up the owner listed on 2026-12-02 (title ellipsis, aligned volume counts, whole-label checkbox targets, the schedule's shift and its days unit).
- An author field or grouping by author.
- Reading direction of scanned books.

## Anti-goals (a failure even if the rest works)

- A reading position, note, pin or progress row lost or left behind when a work leaves or joins a series, on a rescan or on an override.
- A manga or light novel series that comes apart, or whose volumes land in two series, because of the new rule.
- Two standalone works with one title in different libraries or directories becoming one work.
- A file that silently makes no work. Today `admit` refuses an entry with no series without counting it; under this design every readable book makes a work.

## The rule (owner, decided)

One rule for every library, manga and comics included; no setting.

- A directory holding several books, or numbered books, is a series directory: its books are in a series named after the directory.
- **Several books** means several readable book files the scan admits; a loose image or sidecar does not count (my call). A book in two formats in one directory therefore reads as two books: an override settles it.
- **Numbered** means the scan reads a volume number from the name: the markers it reads today (`vol.`, `v`, `第…巻`, `taiyaku-read`'s `VOLUME_MARKERS`), plus, new, a leading number of one to three digits followed by ` - ` (`1 - Dungeon Crawler Carl`), read for EPUBs only so no manga or comics name changes meaning (my call; the owner wants a real novel series as a series in order, so the leading number has to become its volume). *Since 2026-12-14 (O897) the owner has extended the rule to PDFs: a PDF's leading number is read as an EPUB's is. The rule reads by extension alone, so it reaches a PDF in any library, a comic's included; no live comic PDF has a leading number.*
- A directory named as a volume or a range (`v01-05`) is part of the series above it, as derive treats a marked volume's subdirectories today.
- A directory holding exactly one unnumbered book is that book's own directory: the book stands alone. This is how one-shots are detected.
- A directory holding only directories (a library's root, an author's directory) is never a series.
- The directory-shape rule takes the place of seeded rule 1 alone: where rule 1 gave the first directory under the root, the shape rule gives the directory holding the book, or no series. Every later rule layers over it as today, so seeded rule 4's series from the file name still wins inside a series directory, and in a layout one directory deep (every manga and light novel library seen) the holding directory is the first directory: no live series is renamed (my call). Any rule other than the shape rule that gives a series wins, a user's capture or `set_series` rule included, which is how a whole directory is overridden; seeded rule 4 counts on a lone book only where a volume number is read, so a name such as "Ludwig von …" makes no series. This keeps the translation rules working (Harry Potter's three language directories into one series).
- Series directories with the same name are one series, as today. The owner's three "The Complete Greek Tragedies (Chicago, Grene & Lattimore)" directories under Aeschylus, Sophocles and Euripides number 1 to 9 between them and are meant to be one series.
- A lone numbered book (`Hunter × Hunter - Kurapika's Memories`, a `v01` with no v02 yet) stays a one-book series; an override makes it standalone where it is not.

Checked against real layouts on 2026-12-02: in the owner's Books, every book sits in a directory of its own or in a series directory, and no book file sits loose in an author or library directory; in the manga test library the rule picks out exactly its one-shots.

## The library page (owner, decided from mockups with real covers)

- **Together** (default): one grid; series and standalone books mixed, in the page's sort order. A series tile's cover is drawn with stacked edges and says "N volumes"; a standalone book's tile is its cover and title and says "Book", or "N editions" where it has several.
- **Apart**: two sections under the headings Series and Books, each in the page's sort order; the tiles as in Together, stacks included (my call: a tile reads the same everywhere).
- The choice is a View panel preference beside cover size, kept per browser like the other View choices (my call).
- A standalone book's cover opens the reader; the `i` on its cover opens the panel a volume has on a series page (editions, and for an administrator the editor) (my call).
- The filter chips (All, Multi-edition, Unread) and search apply to standalone books too; searching a book's title finds the book itself (my call).
- The Continue strip is unchanged.

## Overrides (owner wants them; scope my call)

In the book's editor, reached from that panel: a Series field (pick an existing series or type a new name), a Volume number, and Standalone. Saved as hand-set values, so a rescan never undoes them, like a hand-set title today. "Standalone" has to be stored as a choice in its own right: today an empty hand value means "not set" and derive re-attaches the derived series. Rules are unchanged (a rule can already set a series and a volume).

## Approaches considered

1. **A directory setting** ("this directory holds single books"): chosen first, then dropped by the owner as confusing; every one of their libraries mixes series and single books (Literature, Light Novels, manga with one-shots), so a per-directory switch is the wrong grain.
2. **Rules only**: add "no series" to rules and write rules per library. Flexible, but every library needs rules and the seeded first-directory rule has to be scoped away by hand.
3. **Automatic for EPUBs only**: the distinction is about directory shape, not format.
4. **Chosen: the directory-shape rule everywhere, plus per-book overrides.**

## What the code does today (recon, main at 79c79d14)

- `work.series_id` is already nullable and a library holds a work through its files' directories (migration 18), so no migration is needed for the work row.
- Derive refuses an entry with no series in `admit` (`derive.rs`, the comment near 1722 and the function near 1800). Rules only ever set values (`rules.rs` near 728); the root's defaults cover key, kind and language, never series.
- Seeded rules (`003_scanner.sql` near 129): 1 = series from the first directory under the root, on the path; 4 = series from the filename before a separator and `v`, on the name. Rule 4 overrides rule 1 today (rules layer in order; `rules.rs` near 527 restores a qualifier). The scanner reads no leading `1 - ` as a volume (`naming.rs` near 129).
- Series rows are found by their sort title (`reconcile_series`), so a series given a new name would be a new row: the reason no live series may be renamed.
- The group key is (series, volume, `Alone`), with series part of a volume-less book's key (`derive.rs` near 1300–1334): with no series, `Alone::Titled` would merge equal titles across the whole store.
- `held_work`'s lookups (`derive.rs` near 3220, 3259, 3286) and `fill.rs` near 347 compare `series_id = ?`, which never matches NULL: left so, a standalone book whose bytes change gets a new row and loses what was read on it.
- The rule editor's preview inner-joins series (`preview.rs` near 54), so it would count unfiled works as lost.
- Browse already returns unfiled works beside series (`browse.rs` near 1310; `/api/library/series` returns `{series, unfiled}`), drawn by `SeriesGrid.tsx` as title-only tiles after every series; the chips skip them (`Library.tsx` near 650) and search turns a book's title into its series' tile (`browse.rs` near 1487).
- `MetadataEditor` edits the title only; `PATCH /api/library/works/{slug}` takes a `series` no screen sends (`metadata.rs` near 557); a hand-set "no series" cannot be stored (`librarydoc.rs` near 811–836).
- Proposals, content matching (no reflowable EPUB is fingerprinted), stamp and ComicInfo need no change.

## Order and size (my call)

A project in three PRs, each landing whole on the NAS (main's CI deploys there):

1. **The library page**: standalone books drawn with covers, stacks on series, Together and Apart, chips and search over books. Safe to ship first: until PR 2, only hand-imported works are unfiled.
2. **The scan rule**: derive admits a book with no series and applies the directory-shape rule in place of seeded rule 1's fallback, with `held_work`, grouping and the preview's counts made right for series-less works. Before it merges, a copy of the NAS libraries' database is derived with it and checked: Light Novels' Royal Academy Stories and Manga's one-shots stand alone, every other series keeps its volumes, no reading position or note moves.
3. **Overrides**: the editor's Series, Volume and Standalone, with Standalone stored as its own value.

## Left to the builder

How the rule is expressed in code, provided it sits where seeded rule 1 sits and every later rule layers over it. **Where rule 1 has been edited or disabled** (my call): PR 2 replaces seeded rule 1 with the shape rule only where it is still as seeded; an edited or disabled rule 1 stays as the user's own rule and is named in the scan's report and the rule list, and the shape rule still runs, the user's rule winning where it gives a series. PR 2's check reads the NAS copy's rule 1 to know which case the live server is in. **A series left with no work** (Look Back's, once the book stands alone) is kept hidden, as derive keeps an emptied series today, and not deleted, so its hand-set titles, tags and ids survive and come back if a book does; moving them onto the standalone work is out of scope (my call). how a standalone work is keyed so equal titles in different directories never merge while translations grouped by a title rule still do; what the Series field offers and how a typed new series is created; the stack's exact drawing.
