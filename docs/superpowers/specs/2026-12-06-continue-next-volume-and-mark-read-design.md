# Continue shows the next volume; mark as read and unread

Owner's design conversation 2026-12-06 (sessions fc5d8914 and this one). Two PRs, in order. Rows: O809 (PR 1), O810 (PR 2), O811 and O815 (the two follow-ups below, filed by PR 1). O816–O817 are claimed for rows a review opens.

## Why

A reader who finishes a volume should find the next one waiting in Continue, without going to the series page, the same way a series comes back when a new chapter arrives (chapters design `2026-12-02-content-matching-chapters-design.md` §8, approved 2026-12-02). Today nothing decides "finished": a volume read to its last page stays in Continue for good, and nothing knows which volume comes next.

Because "finished" will be exact (the last page has been on screen), a reader who stops at an afterword needs a way to say "I'm done with this". The owner asked for Komga's way: select covers, then Mark as read or Mark as unread.

## Goals

1. A finished volume, and a finished standalone book, leaves Continue.
2. When a reader finishes a volume and the next volume is in the library, the next volume shows in Continue.
3. A reader can select covers in the library grid and on a series page, and mark them read or unread, Komga style: a dot on the hovered cover starts selection, shift-click selects a range.

## Non-goals (now)

- Komga's other actions on a selection (collections, read lists, metadata edit, delete, select all). The owner wants them "later", not here.
- A mark on tiles showing read state (O721, O722, owner "not a huge fan" of Komga's corner badge), and reading progress on Continue cards (O132).
- An end-of-volume screen or "next volume" prompt in the reader.
- Removing a work from Continue without marking it (O815, below).
- Opening an unopened volume in the edition the reader read the series in (O811, below).
- Writing `completed_at`. It keeps the meaning `schema/001_initial.sql:205-209` gives it ("finished once and now re-reading").

## Anti-goals

- A false finish: a volume someone is still reading must never leave Continue. A missed finish costs one flick to the last page or a Mark as read; a false one loses a place.
- Anything moving on the page when selection starts or ends (the standing "a choice moves nothing" ruling, O707).
- A click in Select mode that opens the reader, or a shift-click that opens a browser window.

## Owner decisions (2026-12-06)

- **Finished = the item's last page has been on screen** (option A), not "within the last few pages".
- **Multi-select, Komga style**, with Mark as read and Mark as unread; other Komga actions later.
- **On touch (no hover), selection starts from a Select button** in the page head (option C), like Photos on iPad. Not a dot on every cover, not a long press (long press was dropped on iPad on 2026-12-04: Safari's own menu draws over it).
- **Two PRs**: PR 1 Continue next volume, then PR 2 selection. PR 2 depends on PR 1's derived "finished".
- **Approach and the stated calls below accepted** ("ok", ~11:25Z), including the two ruling departures under PR 2.
- **The Continue row is selectable too** (~11:37Z): "it would be useful if you wanted to clear out a bunch of things in that row".
- **Follow-up, recorded not built** (~11:37Z): remove something from Continue even if half-read, as Plex does, especially a suggested next volume the reader does not want to continue for now: O815 below.
- **The next volume opens in its main edition for now** (option A, ~11:35Z), as an unopened volume does from the series page today. The owner wants the better rule recorded as an eventual follow-up, likely as a user-level setting: O811 below.
- The look of PR 2 (dot, check, the Select row) is tried on a scratch server before it is final.

## Approaches

**PR 1, where "finished" is decided.**
- *Chosen:* derive it on the server each time Continue is read: the reader's position on that edition is at the edition's last slot. Both readers save the true last slot whenever the last page is on screen.
- *Not:* a stored "finished" flag written on a page turn. It goes stale: an edition that grows past a finished position must come back (chapters design §8), and 5d moves pages between works.
- *Not:* the browser deciding. It cannot count an edition's last slot (a spread counts as two slots; a book's slots are text blocks; `EditionCard.pages` is neither).

**PR 2, how marks are written.**
- *Chosen:* one new server request that marks a list of works and series read or unread in one transaction, under the usual grant and library checks; a series expands server-side to the works the reader can see.
- *Not:* one request per volume from the browser: the browser cannot find the last slot (above), and many requests fail part-way.

## PR 1: Continue shows the next volume (O809)

### Finished, derived
- A position (user, work, edition) is **at its end** when its slot is the last slot that reader can see in that edition (slots = pages, a spread counting two, `crates/taiyaku-core/src/sidecar.rs:270-274`; for a book, text blocks). For an account that sees the whole edition, that is the edition's last slot. An account granted only some of an edition's files (an edition spanning libraries) sees a shorter edition; its end is the last slot of the last member it can see, in the whole edition's numbering, which positions are stored in (`crates/taiyaku-core/src/narrow.rs`; `put_progress` translates). *My call:* a reader can always finish what they can see, and Mark as read writes the same slot this rule reads.
- A work is **finished** for a reader when the position Continue would open (their most recently updated position on that work, any edition) is at its end. *My call:* the newest position decides, so a volume finished in "en" and glanced at once in "raw" leaves Continue. This replaces today's "any edition with `completed_at` NULL keeps it" (`browse.rs` ~1616-1626; test `a_work_finished_in_one_edition_and_open_in_another_is_still_continuing` changes meaning, it pinned `completed_at`).
- An edition that grows past a finished position is unfinished again and comes back (falls out of the derivation for free).
- `completed_at` is neither written nor used for Continue membership. The home's `read` list (never drawn) becomes "finished by derivation".

### The readers save the true end
- Manga, two-page view: the reader saves a pair's first slot (`web/src/pairing.ts` ~417-422), so the last spread saves one short. When the view shows the edition's last slot, save the last slot. Restoring it must land on the same view.
- Books: the reader saves the first block opening on the page shown (`web/src/bookPages.ts` ~190-199, `BookReader.tsx` ~1272). When the last page shows, save the last block. Restoring it must land on the same page.
- If the reader skips pages at the end of an edition (flagged pages it never shows), "the last page on screen" means the last page it will show; the saved slot must then count as the end. The builder checks whether any such skip exists today.

### The next volume
- **Series order** is today's `one_series` order (`browse.rs` ~1244: volume, volume_end NULLs first, volume_end, id). Put it in one place that both the series page and this rule use, so 5c (the chapter entry after the last volume) and 5d (chapters moving between works) change it there, and Track #3's "next in series" pre-load reads the same thing.
- For each series, the reader's **furthest read** work is the one with the greatest last volume (`volume_end`, else `volume`) among the works they hold a position on (chapters design §8: "each series whose furthest item a reader has read is finished"). Only if that work is finished does the series get a next volume: the first work in series order whose `volume` is greater than its last volume. With 5 finished, 6 never opened and 7 half-read, the furthest read is 7, unfinished: Continue shows 7 and nothing else from the series.
  - Works with no volume number are never furthest and never next (5c/5e give the entry and extras their place).
  - Half volumes count: after 1 comes 1.5.
  - A range book (v01-03, `volume_end` 3) is finished as volumes 1 to 3: next is the first volume above 3. After v01 alone, v02 is next (v01-03's `volume` 1 is not above 1).
  - A skipped volume stays skipped (chapters design §8): with 1 and 3 finished and 2 unread, the furthest read is 3 and the next is 4, never 2.
- The next volume shows only if the reader has **no position on it**. If they have an unfinished one, it is already in Continue on its own; if it is finished, it is not "next".
- **Visibility.** The furthest read is taken over every work in the series the reader's grant shows, whichever library page is open: it is about the reader. The next volume must be visible in the current view, under the same rules as the rest of Continue (grant, `?library=` narrowing, not missing, an edition the reader can see), and works the reader cannot see do not exist for this rule: with 4 outside the grant, the next after 3 is 5. On a library page that does not hold the next volume, the series shows nothing. *My call.*
- **Which edition opens:** the usual `opens` rule (`browse.rs` ~1120-1139): with no position on the next volume, its card shows and opens the hub edition, at its first page, exactly as opening it from the series page does (`web/src/reading.ts` `restore` starts a work with no position at slot 0 of the hub). The link names no edition. Carrying the reader's edition over is O811.
- **Sort:** the later of when the next volume arrived (`work.imported`) and the reader's last read in that series (newest `progress.updated` over the series' works). It is merged with the continuing works by that time before Continue's cap of 20 (`LIST_CAP`).
- **The card** is the ordinary Continue card. *My call:* no new mark; the owner sees it on the scratch server and may ask for one.
- **The last volume** of a series leaves Continue when finished, with no next. When a later volume arrives it shows, sorted by its arrival ("a series comes back").
- **A book in no series** has no next; finished, it simply leaves.

## PR 2: select covers, Mark as read / Mark as unread (O810)

### Where
- The library grid (series tiles and standalone book tiles, `SeriesGrid.tsx`, `VolumeTile.tsx`), search results (the same grid), a series page's volume grid (`Series.tsx` ~398-431), and the Continue row (owner, 2026-12-06: to clear out many cards at once).
- *My call:* not the series page's table layout (no covers).
- **The Continue row.** Its cards (`Library.tsx` ~757-825, `ContinueCard`) have no `.cover-box` and no marks; the dot and the ring/check go in the cover's top-left, as on tiles. The row's layout rulings still hold (O288, O301, O303, O304, O417): selecting draws over the cards and moves nothing. One Select mode covers the page: Continue cards and grid tiles can be selected together, and a shift-range stays within the list of the tile it ends on. A marked-read card leaves the row (a card-count change, which drops the row's place, O301).
- **A next-volume card** (a volume shown because the one before it is finished, with no position of its own): Mark as read finishes it, so the volume after it (if any) shows next. Mark as unread has nothing to clear, so the card stays; taking it out of Continue is O815.

### Starting and leaving Select mode
- **Hover shortcut:** on a device with hover, a hovered cover shows a hollow ring in its top-left corner (free on every cover today; ⇄ is top-right, `i` bottom-right). It shows and hides like `i` (hover, or `:focus-visible`, never left shown by a mouse press, O283, O420). Clicking it selects that tile and enters Select mode.
- **Select button:** a toggle in the page head beside View, on every device. It is the only way in on touch, and lets a keyboard start selection.
- **Leaving:** pressing Select again (even if nothing is selected), deselecting the last cover, Escape (heard last, after the open popover, the `i` panel and the phone drawer, which already stop their own Escape), or leaving the page. A selection does not survive navigation.

### In Select mode
- Every selectable tile shows its state in the top-left corner (empty ring or filled check); `i` and ↓ hide while selecting (*my call*, one control per cover).
- A click or tap on a tile toggles it and never navigates (prevent the link's default, so shift-click opens no window).
- Shift-click selects every tile from the last toggled one to this one, in drawn order. In the "apart" view the drawn order is series then books, which is not the sorted array's order. A range stays within one list.
- Keyboard: Space or Enter on a focused tile toggles it.

### The Select row
- While selecting, "N selected", Mark as read and Mark as unread take the place of the ordinary controls around Select. Select stays where it was, and the series title and head keep their geometry, so nothing below moves. (The reader already has a text "selection bar" for look-up; the library's is "the Select row".)
- With nothing selected, the two actions are disabled.
- After an action, the library views re-read (`invalidateLibraryViews`) and Select mode ends. *My call.*

### What the marks do
- **Mark as read** on a work: write the reader's position on the edition it opens for them, at that edition's last slot (the narrowed sidecar's). Other editions' positions stay; this one becomes the newest, so the work is finished by PR 1's rule and leaves Continue, and its next volume shows.
- **Mark as unread** on a work: delete every progress row this reader has on that work, all editions. Back to "never opened" (`WorkCard.unread`, the Unread chip). Notes are untouched.
- **A series**: the same for every work in it the reader can see (the series listing under grant and `?library=` narrowing).
- Only the reader's own state, so every account can do it, not just admins.
- One request, one transaction; works the reader cannot see are not touched. The route goes in the three route tables (`guarded_routes`, `grant_postures`, `narrowing_postures` in `routes.rs`), each enforced by a test. Concurrent progress writes keep their per-(user, work) order (`ProgressOrder`, `state.rs` ~324-348).

### Rulings this departs from (owner accepted, 2026-12-06)
1. "No tile has more than one control on its cover" (compact-tiles spec, O283): on a hover device a hovered cover shows the dot and `i`. Touch tiles keep one control (no dot).
2. Series tiles are one bare link today; the dot needs a wrapper around the cover so it moves with the cover when the grid reflows (`reseat.ts` glides the tile's first child). Nothing visible changes.

### Scratch-server round (2026-12-15)
Select still opens empty with both actions disabled, and a passive refresh that removes the last selected cover leaves the mode open. The owner asked to keep Select in place as the way in and out, and removed the separate ×. The compact count sits with the controls and can grow without moving the buttons. The action buttons are shorter on desktop, with at least 44 px targets on touch. The hover shortcut and the unselected ring both have a clear centre, a translucent light stroke and a dark contrast edge; the 18 px filled check has a subtle rim and shadow.

## O811, the follow-up PR 1 files (not built here)
An unopened volume opens in the edition the reader last read that series in, wherever it is opened from (Continue, the series page, a link), when the volume has a visible edition with that key; else the hub. Owner 2026-12-06: likely a user-level setting. Today both readers start a work with no position at slot 0 of the hub (`web/src/reading.ts` `restore`) and a Continue or series-page link names no edition, so it touches both readers, the links, and the Continue card's cover (`opens`).

## O815, the second follow-up PR 1 files (not built here)
Remove a work from Continue without marking it read or unread, even half-read, as Plex's "Remove from Continue Watching" does (owner, 2026-12-06). The owner's main case: a suggested next volume the reader does not want to continue for now. Open when it is designed: what brings a removed work back (reading it again; a new volume arriving; never), whether it is per work or per series, and where the action lives (a Select row action beside Mark as read/unread is the natural place once PR 2 exists).

## Left to the builder
- Route names, request shape, and how the slot count is computed (SQL over member pages and spread flags, or the sidecar).
- How the next-volume search is written (SQL or Rust after the query), within the rule above.
- Component structure for Select mode, and the dot's and check's drawing within the existing tile styles.
- Tests: each rule above with a fixture where right and wrong differ (two-page last spread; newest position decides; range book; skipped volume; edition carried over and its fallback; next volume outside the library or grant; shift-range in the apart view; Escape order).

## Post-review amendment (owner approved 2026-12-07)

This supersedes the slot-only finish rule and the reader save rules above. Home derives completion from the newest position and its saved end observation, validated against the edition visible under the reader's grant. The Home library filter decides which cards appear; it does not change what the reader can finish. Home derives and hydrates its cards in one read snapshot. `completed_at` and `read_count` keep their existing meanings.

- **Comics:** A settled, visible final group must draw successfully. Both images of a pair must show; a joined spread names its last logical half. The observation and saved anchor must both resolve exactly to the current grant-visible end. Under D1(a), drawing the last unskipped group can prove the true last slot even when it names a skipped credit. Reopening still shows that saved credit page; O816 tracks reopening on the last unskipped group instead.
- **EPUBs:** Keep the ordinary resume block and save separate end evidence tied to the served EPUB revision. A long final block can be both a partial and a finished position at the same slot. The active edition's final text or artwork must actually show; a held or failed image does not count. An unresolved final inline image prevents a served revision even when only whitespace or invisible controls follow it. On reopening, valid evidence restores the book to its ending in the current layout, read-only. Narrowing and current scanned content must still agree with the revision; Home does not open media files to detect edits before a scan.
- **Saving and compatibility:** A confirmed fresh view or deliberate reading input can record a displayed end without changing slots. Existing-position restore and reflow alone cannot. An ordinary save clears previous evidence, even in the same slot. Old comic and EPUB positions without evidence still resume, including those already on the last slot; none automatically counts as finished. Evidence moves with the winning position, including in versioned progress export/import and database backup. O817 tracks the remaining passive regroup case: regrouping alone does not record progress, and the next qualifying input need not change slots.
- **O810 stays in PR 2.** Mark as read will have to deliberately establish a verified end under the reader's grant; writing the final slot alone will not finish the work. Selection and the mark actions remain separate.
