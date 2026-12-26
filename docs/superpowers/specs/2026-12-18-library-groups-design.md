# Library groups and each account's library order: design

2026-12-18. The owner's rulings from that day's brainstorm; my calls are marked as mine. Opens O932.

## Why

Every account sees its libraries as one flat list in the sidebar, sorted by name. The server decides that order (`browse.rs`, `ORDER BY l.name COLLATE NOCASE, l.id`), and the libraries design of 2026-10-05 made it a non-goal: "No library ordering or icons. Libraries list by name." With the ebook libraries added beside the manga ones, the owner's sidebar mixes Literature, Light Novels and Poetry in among Volumes and Raw. The owner wants to put the manga libraries together and the ebook libraries together, in an order of their own choosing, and see the same arrangement in the iOS app without setting it up twice.

An earlier note (`nas-literature-import.md`, "Let admins create library groups") had an administrator make the groups for everyone. The owner reversed that on 2026-12-18: the arrangement belongs to each account.

## Goals

1. Each account can make named groups of libraries, such as Manga and Ebooks, and put each of its libraries in a group or in none.
2. Each account can order its libraries and groups.
3. The web sidebar draws that arrangement, and a group can be collapsed.
4. Opening a group shows one library page for all its libraries together: one grid, with the chips, sort, search and continue strip narrowed to the group.
5. Any signed-in account edits its own arrangement, on the web and in the iOS app, with the same powers on both.
6. The server stores the arrangement, so web and iOS show the same one and an edit on either reaches the other.

## Non-goals

- A library in more than one group.
- Groups inside groups.
- An administrator setting or seeding another account's arrangement.
- Editing the arrangement on iOS while the server cannot be reached.
- Syncing which groups are collapsed: that stays with each device.
- Collections of series (O704, O705), library icons, and OPDS feeds for groups. The OPDS navigation feed keeps listing libraries by name (my call).
- Changing the order of Configuration → Libraries, the administrator's list of the server's libraries (my call).

## Anti-goals (a failure even if the rest works)

- One account seeing, opening or changing another account's groups, or learning from its own group ids how many groups other accounts have made. Group ids are each account's own (the owner's ruling of 2026-12-19), so `?group=G` names the caller's group G, and an id the caller has no group under narrows to nothing, as an unknown one does, whether or not another account has a group G.
- A save from one device silently undoing another device's edit.
- A library the account can see missing from the sidebar, or shown twice, because of the arrangement.
- Editing kept to administrators.
- The sidebar or the editor shifting under the pointer when a save lands (the owner's standing no-shift preference).

## Owner's decisions (2026-12-18)

1. Groups and order are per account, editable by every account, not an administrator setting.
2. A group can be collapsed in the sidebar.
3. Opening a group shows one combined grid of its libraries (the first of the two options shown: one grid, against one section per library).
4. iOS does everything the web does: make, rename and delete groups, move libraries between them, and reorder. The iOS work comes as a later PR, built by a session on the Mac from a handoff written when it is ready.
5. The arrangement is saved whole, with a revision check (approach 1 below).
6. These proposals, played back and not corrected: a library belongs to at most one group; libraries in no group sit at the top level and are ordered among the groups; a library the arrangement does not place goes at the end, in no group; collapse is remembered per device; no nested groups and no administrator default; a group's page is `/?group=G`; the web editor is a Libraries section on the Account page; a live prototype of the sidebar and editor comes before the real build.
7. The live prototype, tried the same day, settled the web's form, as the Sidebar and Editor sections below describe: in the editor, one drag handle per row in place of a Group select and Move up / Move down buttons; in the sidebar, group headings drawn as the Libraries heading is, in its grey with its rule and no indent, Libraries set a size up, no arrow, the rule after a group's name as its collapse, a closed group marked only by showing no libraries, every heading's rule lowered to the middle of the lower-case letters, and the column's wordmark 2pt larger, its seal in proportion.
   *Changed in PR 2 after the owner's try (2026-12-21): a group's libraries now stand in from its heading, and the Libraries heading is set a size further up, with a group's heading between it and a library's name (the Sidebar section below says how).*

## Approaches

All three share the reading side: the library status the sidebar already reads carries the arrangement, and `?group=G` narrows as `?library=N` does. They differ in how an edit reaches the server.

1. **The whole arrangement, saved with a revision check (chosen).** A save sends every group, name and place, plus the revision it was made from. If another device saved in between, the server refuses with the current arrangement, and the editor shows that instead and says it changed elsewhere. One rule on three platforms, over about a dozen items per account, and a clash is shown rather than merged. An edit made from an old copy is redone by hand.
2. **Each change as its own write, as reading direction does.** Reading direction stores one row per choice with a revision, and iOS queues writes under a writer id and sequence so a retry is safe (`reading_direction.rs`, migration 049, `docs/contracts/reading-direction.json`). For an arrangement this would merge two devices' edits and allow editing offline, but two moves made at once can interleave into an order neither device showed, and every platform needs more code and a larger contract.
3. **The whole arrangement, the last save winning.** The simplest, but a device holding an old copy undoes the other device's changes without a word. Dropped.

The owner chose 1: edits are rare and made by hand, and a clash is worth seeing.

## The arrangement

An account's arrangement is a list of items in order. An item is either a group or a library in no group. A group has an id the server assigns, a name, and its libraries in order. Ids are per account (the owner's ruling of 2026-12-19): each account numbers its groups from 1, two accounts can each have a group 1, and within an account an id is never given to a second group, even after the first is deleted, because clients key a group's collapse and its page's address by id.

- A library appears at most once: inside one group, or at the top level.
- What the server returns lists only libraries the account can see (`Access`, the same check the library status makes today). A library the account can see that the arrangement does not place is added at the end, at the top level, in today's order (name with case folded, then id). An account that has never saved therefore sees today's sidebar.
- A group may be empty, so that one can be made before anything is moved into it. The editor shows empty groups. The sidebar leaves out a group that holds no library the account can see (my call: a heading with nothing under it reads as a fault).
- A group's name is trimmed as a library's is (`libraries::trim_name`, `usable_name`), must not be empty, and must differ from the account's other group names when case is folded the way library names fold (`schema/016_library_names.sql`). The length limit follows library names' if they have one; otherwise the builder sets one.
- The revision is a number per account: 0 while nothing is stored, one more on each accepted save. An administrator adding or removing a library does not change it.
- A library an administrator removes leaves the arrangement with it. A library the account loses its grant to is no longer returned, and the next save drops its place, since a save can only name libraries the account can see; if the grant comes back, the library comes back at the end (my call: simpler than keeping places for libraries the account cannot see).

## Server

### Store

Migration 053 adds the account's arrangement to `taiyaku-library`: a row per account holding the revision and the last group id it gave out, a row per group keyed by account and id (name, position), and a row per placed library (account, library, its group or none, position). Positions run in one sequence for the top level, shared by groups and libraries in no group, and in one sequence inside each group. Account and library deletion cascade, as reading direction's tables do. Column names and the exact shape are the builder's. The number is 053, the next free number on main, and is renumbered at the last rebase if another migration lands first.

### Reading and saving

`GET /api/me/library-arrangement` answers `{ revision, items }`, the arrangement as described above. `PUT` to the same path takes `{ base, items }`, where a group the account already has is named by its id and a new one is sent without an id. It replaces the whole arrangement in one transaction:

- A group left out of the save is deleted. Its libraries are wherever the save puts them.
- An accepted save answers 200 with the stored arrangement and its new revision, including the ids given to new groups.
- A `base` other than the current revision answers 409 with the current arrangement. So does a save naming a library the account can no longer see, or that no longer exists, since it was made from a stale copy (my call: the editor handles both by showing what is current).
- A malformed save answers 400: a library placed twice, a group id the account does not have, an empty or clashing name, a wrong type; a save of more than 1000 groups is refused the same way. Nothing is stored.

Both routes sit under the same posture as `/api/me/reading-direction` (`routes.rs`, OWN): any signed-in account, restricted ones included, acting on its own rows only.

### The library status

`GET /api/library/status`, which both clients read for the sidebar and the server embeds in the first page (`documentStart.ts`), keeps `libraries` and lists them in the account's order, a group's libraries in its place. It gains `arrangement`: the items, without the revision, so the sidebar can draw the groups. A client that predates this, such as an iOS build already installed, still gets the order, since iOS takes its `sortOrder` from the position in `libraries` (`TaiyakuClient.swift`).

The status's other readers do not depend on its order (`Library.tsx`'s empty states, scan lines and title). The builder checks each against the new order.

### A group's scope

`?group=G` is accepted wherever `?library=N` narrows what a reader browses today: the routes in `library_api.rs` (the home lists, the grid, a series page, search and marks) and, from PR 2 on, the first page the server embeds (`document.rs`), which moves with the web that reads it: today's web keys its first-page data by library alone. The administrator's scan routes also take `?library=` (`config_api.rs`, `scan_jobs.rs`), to choose what to scan rather than to narrow a list, and gain nothing. It resolves to the union of `browse::library_scope` over the group's libraries that the account can see, as one `Access::Only`, so a series in two of the group's libraries is listed once. `?group=` and `?library=` together answer 400.

A group id the account has no group under, whether or not another account has one, or a group holding no library the account can see narrows as an unseen library does today (`browse.rs`, `library_scope` returning `None`): the lists come back empty, and a series page answers 404.

## Contract

`docs/contracts/library-arrangement.json` holds a set of visible libraries with names, a stored arrangement, and, for each case, what the status's `libraries` order and `arrangement` must be: the end-of-list rule for unplaced libraries, a hidden library left out, an empty group. It also holds saves and what each stores or answers: accepted, 409 for a stale `base`, 409 for a library gone, 400 for each malformed shape above. Unlike `reading-direction.json`, all three sides load it: the Rust store and API tests, the web's node tests for the sidebar model and the editor's save, and TaiyakuKit's tests.

## Web

### Sidebar

`Sidebar.tsx` draws the arrangement under the Libraries heading, which still opens every library at `/`. The owner settled this form on the live prototype (decision 7).

```
Libraries ────────────     a size up: every library, as today
Manga ────────────────     the name opens the group; the rule collapses it
Volumes
Raw
Ebooks ───────────────     collapsed: no libraries under it
──────────────────────     a plain rule ends the group above
Comics                     a library in no group
```

*Changed in PR 2 after the owner's try (2026-12-21): the build sets a group's libraries (Volumes and Raw above) 8px in from its heading, and steps the sizes down from the Libraries heading to a group's to a library's name, as the bullets below say.*

- A group's heading is drawn as the Libraries heading is: the name in the title face and the sidebar's heading grey (`--muted`), then a rule (`--line`) to the column's edge. The Libraries heading is set a size up (`--text-body` against `--text-ui`) so it reads as the heading over the groups; the other sidebar headings keep their size.
  *Changed in PR 2 after the owner's try (2026-12-21): three sizes step down the list. The Libraries heading is `--text-h3` (20px at a 16px root), a group's heading half way between it and a library's name (`--side-group`, 18px), and a library's name `--text-body` (16px); Theme keeps `--text-ui`. A one-line library row is the root's line tall (24px at a 16px root), and a group's heading is as tall wherever its title face fits inside that line, as it does in Chromium and Firefox (WebKit draws it a quarter of a pixel taller); under a coarse pointer each is 44px. Each row stands the list's gap from the next. A group's name stands on a library row's baseline, so the step from a group's heading to its first library is the step from one library to the next; under a coarse pointer each row's words are centred in it instead. A group after another row takes `--space-2` more room above it (`--space-3` under a coarse pointer), and one at the top of the list takes none; and the middle of the Libraries heading's row stands one step over the middle of the first row.*
- The group's name is a link to `/?group=G`, carrying the chip and sort as library links do.
- The rule after the name is the collapse: one button filling the rest of the row, at least 24px tall, with `aria-expanded`, `aria-controls` and an accessible name such as "Manga libraries", its title saying "Show Manga" or "Hide Manga". The rule is solid whether the group is open or closed, and thickens under the pointer; a closed group shows no libraries under its heading, and nothing else marks it (the owner turned down an arrow, a dashed rule and a count).
- Every sidebar heading's rule sits at the middle of the lower-case letters, about 0.2em below where the flex centre puts it (the middle of the capitals), drawn with a transform so nothing around it moves. This lowers main's existing sidebar headings' rules too.
  *Changed in PR 2 after the owner's try (2026-12-21): where `round()` is known, a group's rule rounds its 0.2em down to the whole pixel, 3px at its 18px, where the other headings round to the nearest (4px under the 20px Libraries heading): a group's name stands on a library's line, which sets its letters a little higher in the row. The lowering is still a whole number of pixels.*
- Libraries sit flush under their group's heading, with no indent, so a group costs the column no width. The column keeps its 14rem.
  *Changed in PR 2 after the owner's try (2026-12-21): a group's libraries stand `--space-2` (8px) in from its heading, on every line of a name that wraps, and a library in no group stays flush. The indent is the link's own padding, so it is part of what is pressed. The column keeps its 14rem.*
- A library in no group that follows a group has a plain rule above it, so it does not read as the group's last library (a prototype call the owner left standing).
  *Changed in PR 2 after the owner's try (2026-12-21): the rule takes the room above it that a group would, and lies about midway between the words above and below it.*
- Whether a group is collapsed is kept in `localStorage`, per device, keyed by account and group id (ids are per account, so two accounts on one browser each have a group 1), following `prefs.ts`'s naming.
  *Added in PR 2: the browser also mirrors the collapsed groups into the display cookie (`taiyaku_display`, as `collapsedGroups`), so that the server-rendered first page draws them closed. The browser's store stays authoritative: a group the cookie has no room for opens on that page and closes on hydration.*
- When the current page is a library inside a collapsed group, the group's name is drawn as current (the accent) so the reader can see where they are (my call). The accent appears nowhere else in a group's heading.
- The phone drawer is the same Sidebar.
- The column's wordmark: the name *taiyaku* is set 2pt larger than today (`--text-h3` plus 2pt), and the 対訳 seal grows by the same ratio, its padding with it (12px to 13.6px). The name's letters are centred on the seal, not its text box: the title face's ascent is far deeper than its descent, so the name is lifted 0.155em (3.5px at this size), as an offset that moves nothing else. The phone bar's wordmark is unchanged (owner, on the prototype).

### A group's page

`Library.tsx` answers `?group=` as it answers `?library=`: `library.ts`'s `libraryParam` and `narrowedTo` gain a group counterpart, the page's title is the group's name, and an unknown group draws "No such group", as an unknown library draws "No such library". Links out of the page carry `?group=` as they carry `?library=`: a series page, the way back (`Series.tsx`, `back.ts`), and search, which searches the group.

### Editor

The Account page (`Account.tsx`, the page form) gains a Libraries section, a `Section level={2}` from `settingsLayout.tsx` like Password and API keys, listing the arrangement: groups as boxes holding their libraries, libraries in no group between them. It is not added to the reader panel's form (my call: arranging the sidebar is not a reading action).

- Every row, group or library, has one control for moving it: a drag handle, a button named for the row ("Move Volumes"). The owner chose it over a Group select and Move up / Move down buttons, which read as redundant (decision 7).
  *Changed in PR 2 after the owner's try (2026-12-22): a group's handle is no longer a library's ⠿ button in the name's row but one button down the whole left side of the group's box, from its top edge to its bottom, beside the name and the libraries: 29px wide, a library handle's 30px less the box's 1px edge so that the group's name starts where a name at the top level does, and 44px under a coarse pointer. It has no ground or edge of its own. A 1px rule in `--line` runs down it and stops 8px short of the box's top and bottom edges, a grip of six dots stands level with the group's name, and pointed at or focused both turn `--muted`, by colour alone; keyboard focus draws its ring inside the handle, along the rule.*
  *Changed after PR 2 (2026-12-22): at rest the grip is drawn in `--line-strong`, at least 3:1 against the box's ground as WCAG 2.2 asks of a control's marks (1.4.11), where `--line` gave it 1.38:1 in light and 1.62:1 in dark. The rule beside it stays in `--line`.*
  *Changed in PR 2 after the owner's try (2026-12-22): a group's box keeps as much room under its last library's handle as over its name's capitals. Under the last library it adds half the name's line (34px, a button's height, or 44px under a coarse pointer) less the 0.3em (5.4px at 18px) by which the title face's capitals stand over the middle of their line, so the room under is 19.6px at a fine pointer and 24.6px under a coarse one, the box's 8px padding included, and the capitals' top falls within a tenth of a pixel of the same room above. That holds while the last library's name is one line: a name that wraps makes its row taller and the handle stands in the middle of that row, so the room under the handle grows with each added line, while the room under the row stays as it is. An empty group takes that added room half over its name and half under, so its name stands in the middle and its box is a group's with libraries less a row and a gap for each, which a drag counts on.*
- The handle works by pointer, mouse and touch alike, on pointer events rather than native drag and drop, which does not work dependably with touch: `touch-action: none` on the handle, a placeholder where the row will land, and the row following the pointer. A library can land anywhere, into, within or out of a group, an empty group included; a group can land only between top-level items.
- The handle works by keyboard: Space or Enter lifts the row, ArrowUp and ArrowDown step it one place at a time through every place a row of its kind may take (so a library steps into a group at its edge and out of the other side), Space or Enter drops it, and Escape puts it back. Focus stays on the handle. An `aria-live` region says where the row is at each step ("Volumes, in Manga, 2 of 2"; "Volumes, top level, after Manga") and what the drop or cancel did.
- A New group control takes a name. A group's name can be edited where it is shown. Deleting a group asks nothing and moves its libraries to the top level, where the group was, since no reading data is lost (my call).
  *Changed in PR 2 after the owner's try (2026-12-21): a group's name is drawn as the sidebar draws a group's heading, in the title face, `--muted` and weight 600 at a group heading's size (18px, and never under the 16px floor for a field under a finger), with a rule in `--line` from the name on to Delete, so a group's row does not read as a library's. The name's box is as wide as its words, and a name too long for the row is cut short with an ellipsis until it is edited.*
- A drop saves; a step never does. The editor sends one save at a time, each based on the revision the last answer gave, so its own quick edits never clash with each other.
- On a 409 the editor draws the current arrangement and says the libraries were changed elsewhere. On another failure it says the change was not saved and keeps the last stored arrangement on screen.
- After a save the sidebar shows the new arrangement without a reload. Nothing shifts under the pointer when a drop saves.

*Added in PR 2: a message on the editor's status line never moves what is below it. The line keeps, from the first draw, the room its longest fixed sentence (the 409's) takes at the current width, and a longer message, such as a refusal naming a group, is drawn over what follows the section.*

The prototype held the arrangement in the browser and merged the group's libraries on the client; neither carries into the build, which stores the arrangement on the server and narrows by `?group=` there.

## iOS

### Cache

The app stores each server's arrangement with its libraries (a GRDB migration: a table of groups with name and order, and each library's group), so the sidebar keeps its groups offline. `sortOrder` keeps following the position in the status's `libraries`.

### Sidebar

With one Taiyaku server and no other sources, the arrangement sits under Libraries. With several sources, each server's arrangement sits inside that server's section, as its libraries do now (`AppRouter.swift`; the iOS sidebar design of 2026-12-14, §7.1). A group can be collapsed, remembered per device, keyed by server, account and group, and its label opens the group. The compact layout's library chips (`LibraryView.swift`) must still reach every library. They do not reach the groups, which only the sidebar opens (the owner's ruling of 2026-12-25, below).

*Changed in PR 3 after the owner's try (2026-12-23; the paragraph of 2026-12-25 below replaces what it says of the compact chips, but for how the row scrolls): with several sources, a server's whole section collapses too, remembered per device and source, and its name opens every library of that server on one page. The name is drawn in the accent, and VoiceOver calls it selected, while no row in view stands for the open page: while that page is open, or while the collapsed section hides the open library or group. OPDS sources' sections, which collapsed already, have the same heading; an open one marks the source's page by its "All in …" row alone. In the compact layout such a server with two or more libraries has a chip for that page, before those of its libraries and groups and with an icon of its own, which stands for the server wherever the app names it as the place something is in; the Sources screen keeps the books. The row of chips scrolls to the lit one when it appears, when another page is opened, and when its width or the text size changes. A search that begins or ends, which renames All, moves the row only to keep a lit chip in view that was in view. VoiceOver calls a collapsed group selected too, while it hides the open library. A group's libraries stand in 10 points from its name, not 20.*

*Changed after the owner's try of the compact layout (2026-12-24; the paragraph of 2026-12-25 below replaces most of it): with two or more sources the first chip is a menu of them, All Libraries and then each source by name, with a checkmark at the open one. With the chips of every source in one row, nothing said that there were more sources further along, or how to switch to one. On All the row still holds every source's chips, so a library stays one tap away. Once a source is open, itself or one of its groups or libraries, the first chip has its name and icon and the row holds only its groups and libraries. The menu replaces the chip for all of a server. The first chip is lit on All and for a whole source, and not beside a lit group or library; a server with one library lights that library's chip, as the two pages are the same. An OPDS source with several libraries is one menu chip on All, as its libraries can be many, and has a chip for each once it is open. A server's name follows a shared name on All only. A row of another source's chips is shown from its start, or as little further along as the lit chip needs. A search does not rename the first chip, so widening one takes two taps, the menu and All Libraries, where it took one. VoiceOver calls the chip "All Libraries, source menu" or "Office, source menu". With one source there is no menu, and the row holds the chips it held. The lit color goes from chip to chip at once, where it faded, with one source too: a row still growing in an animation cannot be scrolled to its end. With Reduce Motion, opening a page from the chips animates nothing, neither the row nor the page.*

*Changed after PR 3 (2026-12-24): VoiceOver calls a library in a group "Volumes, in Manga", in the sidebar and in the editor, as only an indent says it to the eye. In the editor its handle and its menu are called by that name too, and it follows a move of the library and a rename of the group. Voice Control is still told the names that are drawn, "Volumes" for that library and "All" for the source menu, but not for the drag handle: UIKit calls that by the row's spoken name, "Reorder Volumes, in Manga", and has no other for Voice Control. No practised VoiceOver user has tested anything this design says of VoiceOver.*

*Changed after the owner's tries of the source menu (2026-12-25): with two or more sources the compact chips are the first chip and one chip for each source, the same row on every page. The owner found groups in the row confusing, tried a row with a plain chip for each library, and asked instead for a row of sources, each chip opening all of its source or one of its libraries. The first chip is a menu, always named All: All Libraries, then each source, with the checkmark at the open one. The chip of a source with two or more libraries, a Taiyaku server or an OPDS source, is a menu of "All in …" and its libraries, and is named "Source · Library" while one of them is open. The chip of any other source (local imports, a source with one library or none yet) is a plain button that opens it, lit on the page of its only library too. A server's libraries stand in the order of the arrangement, a group's at the group's place, with no sign of the group. So a whole group opens in the sidebar only, not on an iPhone or in a narrow window, which the owner accepts. A group's page stays open when the window gets narrow, and lights its source's chip. With one source there is no menu: All, then a plain chip for each library, also of an OPDS source. No chip is lit then for a group, as a lit All would be wrong in a search of it. With one source or several, a search of a group in a narrow window is named where its results are, by the heading "Search Results in Manga" and by the message of the page without matches; a wide window has its picker with This Group. With one source the page for all of the source, which the sidebar can open, lights All. Every title but the only source's All is cut at 220 points; in "Source · Library" the source's name gives way first, then the middle of the library's. VoiceOver calls the chips "All Libraries, source menu" and "Office, Volumes, library menu". This replaces the compact chips of the paragraph of 2026-12-23, those of a server's page, its libraries and its groups; how the row scrolls stays. Of the paragraph of 2026-12-24 there remain the menu of sources, the two taps that widen a search, the lit color and Reduce Motion. The first chip no longer takes the open source's name, the row no longer changes with the source or returns to its start, and no source's name follows a library's.*

### A group's view

The app browses a library from its stored catalogue, not from the server (`AppRouter.swift`, `scopedSeries(for:)`; `CatalogStore.fetchSeries(taiyakuLibraryID:)`), which it fills at each refresh by fetching one grid per library with `?library=N` (`TaiyakuClient.swift`, `buildCatalogSnapshot`) and storing each library's own counts and cover (`taiyaku_library_series`). Merging two libraries' rows on the device cannot give a group's tiles the counts the web shows: in a group of Volumes and Raw, one series sits in both with different editions, and the web's group grid counts both together. So the refresh also fetches one grid per group with `?group=G` and stores it the same way, and a new scope carrying the server and the group reads that (my call: exact, at one request per group, and the stored group grids are refetched when the arrangement changes). Search within a group sends `?group=G`, as search within a library sends `?library=N` (`LibrarySearch.swift`).

*Changed in PR 3: a series opened from a group loads once for each library of the group that holds it (`?library=N`; each of the group's libraries when none is known to), not once with `?group=G`. The app stores volumes by library, so the union is exact and a library's own page stays right. All the answers are stored together or none is.*

### Editor

Settings gains Libraries beside Reading Direction (`SettingsView.swift`), one section per Taiyaku server, built the way `DirectionSettingsView` is: the arrangement in an editable list, reordered by dragging, groups made, renamed and deleted, and a library moved between groups from a menu. It saves as the web editor does, with the same 409 handling. When the server cannot be reached the list is read-only and says so. After a save the app applies the answer to its cache and the sidebar redraws.

*Changed in PR 3: the editor is called Arrange Libraries and stands in Settings' Library section, not beside Reading Direction, which by then was in Reader Defaults.*

*Changed in PR 3 after the owner's try (2026-12-23): a group's libraries stand 10 points in from its row, as in the sidebar; at the accessibility text sizes a line in the margin marks them instead.*

*Changed in PR 3 after the owner's try (2026-12-23): a group held by its handle moves with its libraries, which are drawn right under its row, where they had stayed behind until it was let go. The rows after the group close up, and the gap is as tall as the group. It goes past a library or a whole group once the held group's nearer edge is past the middle of that one, as a tall group would hang far over its neighbours before the finger reached them, and back once that edge is 4 points past the middle again, as a finger that rests is not still; an empty group goes where the finger is, as a library does. The gap opens only where the group can land, so never between the rows of another group. The list keeps the libraries at their places until the drop, as a change to its rows would end the drag.*

*Changed after PR 3, on the owner's try of it (2026-12-24): a held library or group is a card of its own with four round corners, wherever its gap is. UIKit gives it those of the gap's place, so they were round at the first place, square elsewhere, and jumped between the two. The corners and the shadow change in a quarter of a second as the row is lifted, and again on its way to its place, where they are those of the place. With Reduce Motion they change at once. When the place is out of view, UIKit takes the rows away as they are let go, so the card carries a picture of them until it is out of view too.*

The iOS PR is built by a session on the Mac, which runs the Simulator and device checks and whose PR the owner merges (owner, 2026-12-18). Its plan and handoff are written once PR 2 has merged, so they describe the server and web as they shipped.

## Docs and status

- `docs/status.md` opens O932 (each account's libraries list by name, with no groups), following the open-items ritual. PR 1 opens it, PR 3 closes it, and each PR's row text says what is done and what remains.
- `docs/guide/reading.md`, which describes the sidebar, gains how to arrange libraries on the web and in the app.
- The libraries design's non-goal "No library ordering or icons" gets an italic line saying this design has replaced its ordering half, as that spec marks its other superseded lines.
- `browse.rs`'s doc comment on the status's name order is updated in PR 1.

## Delivery

0. **The prototype:** throwaway, decision 6. Tried on 2026-12-18; what it settled is decision 7.
1. **PR 1, server and contract:** the migration and store, `GET` and `PUT /api/me/library-arrangement`, the status's order and `arrangement`, and `?group=` on every narrowing route. Nothing changes for an account that has not saved one, which the corpus and a copy of the live library show before merge, since a merge to main deploys.
2. **PR 2, web:** the sidebar, the group's page and the editor, as the prototype settled them.
3. **PR 3, iOS:** the cache, sidebar, group view and editor, built by a Mac-side session from a handoff written after PR 2 merges.

Every new test is checked by applying the defect it names by hand and watching it fail (`docs/ci.md`). Each PR gets a whole-branch review and a claim check before it opens.

## Left to the builder

- Column names, indexes and the migration's exact shape.
- The group name's length limit, if library names have none.
- How the editor draws a save in flight, within the no-shift rule.
- The exact error bodies of the 400 and 409 answers, held by the contract.

## My calls, for the owner to check

1. OPDS feeds and Configuration → Libraries keep listing by name.
2. The sidebar leaves out a group with no library the account can see; the editor shows it.
3. A library whose grant is removed loses its place at the next save, and comes back at the end if the grant returns.
4. A save naming a library that is gone or hidden answers 409, like a stale base.
5. A library's collapsed group has its name drawn in the accent while that library's page is open.
6. The editor is on the Account page only, not in the reader panel.
7. Deleting a group asks nothing and leaves its libraries at the top level.
8. Three PRs: server, web, iOS.
9. The prototype kept the arrangement in the browser and ran before PR 1, so the trial could still change the stored shape (it did not).
10. iOS fetches and stores one grid per group at each refresh, so a group's tiles match the web's.
