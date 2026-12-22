# Reading progress on covers (O132, web and iOS)

2026-12-21. Settled by the owner on a throwaway prototype: the web app on a
scratch server with an invented example library (comics and books, some
part-read, some finished, one suggested next volume), tried in light and dark
and at phone width. The prototype was a throwaway (not kept); it had no tests and skipped the
reader's own page and percentage rules (below). This work closes O132, and
opens one item for iOS (Non-goals). It is a project in size: a server change,
the web app and the iOS app.

## Why

A reader marked a part-read volume as unread and "nothing happened": the card
stayed in Continue because the volume before it was finished, so the volume
came straight back as the suggested next one. Nothing on the card said that
it had changed from "half read" to "suggested". Showing how far each volume
is read, on its cover and in Continue's caption, answers that at a glance:
"Vol. 4 · 62%" turns into "Vol. 4 · Up next".

O132 already asked for this on 2026-09-18 (a bar and "Vol. 1 · page 8" in
Continue, chosen by a setting), and the owner asked on 2026-11-14 to take it
up as a quick follow-up to the Continue row's alignment.

## What the owner settled (2026-12-21)

1. **A line on every part-read cover.** A 2 px line at the foot of the cover,
   filled with the accent colour to the share read, over a track in the
   page's colour. Only part-read volumes and books carry one: unread and
   finished covers stay clean. It is easy enough to see at arm's length on a
   phone ("yes").
2. **A 1 px edge above the line, in the page's colour.** Under Paper the
   accent (`#b0361d`) disappeared into a red cover (the example library's
   *The Red Index*), so only the unread remainder showed. The edge keeps the
   fill apart from any cover. It is light under Paper and dark under Ink,
   where it barely shows. Tried on the prototype ("let's try it").
3. **Words in Continue's caption.** A book shows a percentage
   ("Vol. 4 · 62%"), a comic shows a page ("Vol. 3 · page 19"), and a
   suggested next volume says "Vol. 2 · Up next" and has no line. A work with
   no volume number drops the "Vol. N · " part ("45%").
4. **"Up next" is enough.** The words explain why a volume marked unread stays
   in Continue; removing a card from Continue stays O815's question.
5. **Series tiles count what is read.** "5 volumes · 2 read" under a series
   tile in the grid. The stacked cover is left alone: no line on a series.
6. **One View checkbox for the grid,** "Reading progress", turning the
   grid's and the series page's lines and the series tiles' "N read" on and
   off. It is separate from Continue's setting, so a reader can keep Continue
   on Covers and still see progress in the grid.
7. **Continue's setting becomes Off / Covers / Progress** (O132, 2026-09-18):
   the `continueStrip` checkbox turns into three choices. Covers is today's
   strip; Progress adds the line and the place words.
8. **The lines in Continue sit at one height across the row,** whatever shape
   each cover's own image is.
9. **iOS is in this design,** with the same line, captions, series count and
   settings.
10. **iOS's corner marks.** The unread-count badge on an iOS series tile goes,
    since "N read" under the tile says it. The checkmark on a finished volume
    in iOS's series detail stays, as the only finished mark iOS has, and
    hides when Reading progress is off.
11. **iOS shows progress made on another device.** A volume iOS holds no
    position for, but the server says is part-read, gets its line from the
    server's figure, even though that can differ by a few percent from what
    the iOS reader would show. Once the volume is read on the device, the
    device's own figure takes over.

## Goals

- The line, the edge, the captions, the series count and both settings above,
  on the web (Continue, the library grid, the series page's volume list) and
  on iOS (Continue, the library grid, the series detail's volume tiles).
- The figures agree with the reader. A comic's "page N" is the page its
  reader shows at that position. The line's fill, and a book's percentage, is
  the share that client's own reader shows on its progress line at that
  position. A number on the cover that disagrees with the reader by a few
  percent is worse than none.
- Continue's lines share one height, held by a test on each client.

## Non-goals

- Removing a work from Continue (O815).
- A finished mark on volume and book tiles (O722 stays open for them; series
  tiles get "N read", which covers its case for series).
- "Up next" on iOS. iOS builds Continue from the volumes it holds a part-read
  position for, on the device, and suggests no next volume there. Adding
  suggestions to iOS Continue is a new open item that this work opens.
- Syncing these settings between web and iOS: each stays on its device, as the
  other View settings and iOS's own settings do today.
- Making web and iOS agree with each other where their readers already
  disagree (the web reader counts slots, so a joined spread weighs double; the
  iOS reader counts pages). Each client matches its own reader, except where
  iOS holds no position of its own (item 11).

## Anti-goals

- A badge, dot or corner mark on the art. The owner is "not a huge fan" of
  Komga's corner badge (O722), and covers already carry the selection ring and
  the edition marks.
- Anything that moves Continue's row: its pitch, fade and line stay as
  2026-11-14's design left them, and a card is no taller with progress than
  without. Nothing shifts when the page hydrates.
- More database statements per listed work in `browse::home`: the test
  `home_costs_the_same_number_of_statements_however_many_works_it_lists`
  stays green unchanged.

## Approaches

Considered on 2026-12-21, before the prototype:

1. **A hairline on the cover's foot** on part-read volumes. Read at a glance;
   unread and finished covers stay clean. *Chosen, everywhere.*
2. **Words in the caption** ("Vol. 3 · 38%"). Precise, but slow to scan
   across a big grid. *Chosen for Continue only.*
3. **A half-filled dot beside the title.** The quietest and needs no server
   data, but says only "started", not how far. *Not chosen.*
4. **A count on series tiles** ("7 volumes · 3 read"); the server already
   sends the count. *Chosen.*

A corner badge was ruled out (Anti-goals). For the grid's setting, one View
checkbox was chosen over letting Continue's Progress choice also govern the
grid, which would have hidden the grid's progress from a reader who turns
Continue off. iOS was brought into this design rather than left to a later
item.

## How it works today, and what changes

### Server

- `browse::home` (`crates/taiyaku-library/src/browse.rs`) lists the
  part-read works and the suggested next volumes (`next_volume`); a
  suggestion carries `unread: true` and no position. Its JSON is
  `/api/library/home` in `crates/taiyaku-serve/src/library_api.rs`.
- **Change:** each part-read `WorkCard` in Continue, the grid's works and the
  series page's volumes carries its place in the edition it opens: the page
  the reader would show (comics) and the share the reader would show (both
  kinds), from the newest position `finished.rs` already resolves
  (`Newest.at`, `layouts_of`; `Edition::member_page` in
  `crates/taiyaku-core/src/sidecar.rs` turns a slot into a member page).
  The prototype's `places()` gets the page right but takes its share from
  page counts, not the reader's slot count, and from text blocks for a book,
  where the web book reader weights by characters (`web/src/book.ts`
  `blockAt`).
- `SeriesCard.finished` already counts a series' finished works for the
  reader, and the web type has it: "N read" needs no server change.
- `DocumentPresentation.continue_strip` (`crates/taiyaku-serve/src/document.rs`)
  is a boolean read from the document-preferences cookie with
  `deny_unknown_fields`; any value it cannot parse drops the whole cookie.
  It becomes the three-way value, still accepting the old boolean, and the
  prerender draws the same strip, line and words the app hydrates to.

### Web

- Continue (`web/src/Library.tsx` `ContinueCard`), the grid's
  `VolumeTile` and the series page's volume list share `Cover`; every
  cover is a 2:3 box with `object-fit: cover` (`web/src/styles/library.css`),
  so a line drawn inside the cover box, at its foot, is at one height across
  Continue's row and across a grid row. Keeping the line inside that box is
  what holds item 8.
- `continueStrip` is declared in `web/src/browseModule.ts`, stored by
  `loadBrowsePrefs` and `documentPreferences.ts` (cookie `version: 2`).
  It becomes Off / Covers / Progress, a key with `options` (drawn as a
  select by `settingsFields.tsx`). A stored `true` reads as Progress and
  `false` as Off.
- "Reading progress" is a new boolean View key in `browseModule.ts`, listed
  in the Library's `LIBRARY_VIEW` and in the series page's View keys.
- The series tile's caption is `volumeCount` (`web/src/browseTerminology.ts`,
  drawn in `SeriesGrid.tsx`); it gains " · N read".
- The `i` button sits on the cover's bottom-right corner (O417) and so over
  the line's end; it stays on top, as it is.

### iOS

- Continue comes from `CatalogStore.fetchContinueReading` over the device's
  `reading_progress`, so it works offline and never reads `/api/library/home`;
  it draws `ContinueReadingCard` (`AppUI/LibraryView.swift`). Each card
  already has a 3.5 pt bar (black at 45 % under an accent fill) and a caption
  from `VolumeProgressFormatter`: "42%" for a book, "p. 5 / 24" for a comic,
  with no volume number. The series detail's volume tiles
  (`AppUI/SeriesDetailView.swift`) draw the same bar; `SeriesGridTile` has
  none and says "N volumes".
- **Change:** the bar becomes the line above (2 pt, with a 1 pt edge in the
  background colour) on Continue, the series detail's volume tiles and a book's
  tile in the library grid; the captions take the web's words ("Vol. 3 ·
  page 19", "Vol. 4 · 62%"); `SeriesGridTile` says "5 volumes · 2 read".
  Every cover is already a 2:3
  box (`TaiyakuTheme.coverAspectRatio`, image filled and clipped), so the
  line inside it holds item 8.
- Two settings in iOS's Settings, stored on the device with the other
  preferences: Continue as Off / Covers / Progress, and Reading progress.
  Today iOS's Continue is always shown, as Progress.
- The share is the one the iOS reader shows (`progressFraction`; a book's
  `bookLocator.bookProgress`). For a volume with no position on the device
  that the server reports as part-read (`serverReadState`), iOS takes the
  server's place instead (item 11), so it reads the new place field from the
  server's work JSON (`TaiyakuWorkCardDTO` has none yet). iOS's Continue still
  lists only the volumes the device holds a position for.
- `SeriesGridTile` loses its unread-count capsule (item 10); the series
  detail's finished checkmark follows Reading progress.
  `clients/ios/README.md` (its "series badges, checkmarks" line) changes
  with it.

## Calls I made (the owner can overrule)

- **Defaults:** Continue on Progress and Reading progress on, for new and
  existing readers alike, since the owner wants to see it.
- **"N read" counts finished works only** and is left out at zero
  ("5 volumes"). A whole series read says "5 volumes · 5 read".
- **One set of words for both clients,** held by a shared contract in
  `docs/contracts/` (extending `browse-terminology.json`, or a new file
  beside it) that the web and iOS tests both load: each case gives a kind,
  volume number, page, share or suggestion, and the caption.
- **The line's geometry** (2 px or pt, the 1 px or pt edge, inside the box at
  its foot) goes in `cover-geometry.json` if that contract is where both
  clients already take their cover measurements from.
- **iOS's "N read" is the server's count:** the tile's volume count less the
  unread count iOS already stores from `SeriesCard.finished` (O915). It
  includes volumes finished on the web and matches the web's figure; the
  device alone holds a series' volumes only once its detail screen has been
  opened.
- **iOS's series detail keeps its place words** under each volume
  (`VolumeProgressFormatter.seriesVolumeSubtitle`), in the contract's words
  without the volume number, which the heading already shows ("page 5",
  "42%"; "Completed" and "24 pages" as now). With Reading progress off they
  give way to the page count. The web's series page stays without words, as
  the owner chose for the grid.
- **Accessibility:** in the grid the line is an image labelled "N% read"; in
  Continue it is hidden from assistive tech, since the caption says the same.
  iOS gives the same labels.
- **A multi-edition work** shows the place in the edition that opens, and the
  grid draws a line only when the edition shown is that one (as the prototype
  does).

## Left to the builder

- How the server gets the share a book's reader would show, given that the
  web book reader weights by characters: for example by keeping each text
  block's length at scan time, or by the reader saving its share with the
  position. Whatever it is must keep `browse::home`'s statement count.
- The JSON shape of a work's place, as long as it carries what the caption and
  line need.
- How the work splits into pull requests (for example the server and web
  first, then iOS), and the docs each one updates: `docs/guide/reading.md`
  (Continue and the View panel), `docs/guide/libraries.md` where it shows
  the View settings, and the status rows (O132 closed; the new iOS "Up next"
  item opened).
- The tests, including on each client a Continue row of differently shaped
  cover images whose lines share one height.
