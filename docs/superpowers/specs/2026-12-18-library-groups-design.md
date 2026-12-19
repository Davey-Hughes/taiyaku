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

- A group's heading is drawn as the Libraries heading is: the name in the title face and the sidebar's heading grey (`--muted`), then a rule (`--line`) to the column's edge. The Libraries heading is set a size up (`--text-body` against `--text-ui`) so it reads as the heading over the groups; the other sidebar headings keep their size.
- The group's name is a link to `/?group=G`, carrying the chip and sort as library links do.
- The rule after the name is the collapse: one button filling the rest of the row, at least 24px tall, with `aria-expanded`, `aria-controls` and an accessible name such as "Manga libraries", its title saying "Show Manga" or "Hide Manga". The rule is solid whether the group is open or closed, and thickens under the pointer; a closed group shows no libraries under its heading, and nothing else marks it (the owner turned down an arrow, a dashed rule and a count).
- Every sidebar heading's rule sits at the middle of the lower-case letters, about 0.2em below where the flex centre puts it (the middle of the capitals), drawn with a transform so nothing around it moves. This lowers main's existing sidebar headings' rules too.
- Libraries sit flush under their group's heading, with no indent, so a group costs the column no width. The column keeps its 14rem.
- A library in no group that follows a group has a plain rule above it, so it does not read as the group's last library (a prototype call the owner left standing).
- Whether a group is collapsed is kept in `localStorage`, per device, keyed by account and group id (ids are per account, so two accounts on one browser each have a group 1), following `prefs.ts`'s naming.
- When the current page is a library inside a collapsed group, the group's name is drawn as current (the accent) so the reader can see where they are (my call). The accent appears nowhere else in a group's heading.
- The phone drawer is the same Sidebar.
- The column's wordmark: the name *taiyaku* is set 2pt larger than today (`--text-h3` plus 2pt), and the 対訳 seal grows by the same ratio, its padding with it (12px to 13.6px). The name's letters are centred on the seal, not its text box: the title face's ascent is far deeper than its descent, so the name is lifted 0.155em (3.5px at this size), as an offset that moves nothing else. The phone bar's wordmark is unchanged (owner, on the prototype).

### A group's page

`Library.tsx` answers `?group=` as it answers `?library=`: `library.ts`'s `libraryParam` and `narrowedTo` gain a group counterpart, the page's title is the group's name, and an unknown group draws "No such group", as an unknown library draws "No such library". Links out of the page carry `?group=` as they carry `?library=`: a series page, the way back (`Series.tsx`, `back.ts`), and search, which searches the group.

### Editor

The Account page (`Account.tsx`, the page form) gains a Libraries section, a `Section level={2}` from `settingsLayout.tsx` like Password and API keys, listing the arrangement: groups as boxes holding their libraries, libraries in no group between them. It is not added to the reader panel's form (my call: arranging the sidebar is not a reading action).

- Every row, group or library, has one control for moving it: a drag handle, a button named for the row ("Move Volumes"). The owner chose it over a Group select and Move up / Move down buttons, which read as redundant (decision 7).
- The handle works by pointer, mouse and touch alike, on pointer events rather than native drag and drop, which does not work dependably with touch: `touch-action: none` on the handle, a placeholder where the row will land, and the row following the pointer. A library can land anywhere, into, within or out of a group, an empty group included; a group can land only between top-level items.
- The handle works by keyboard: Space or Enter lifts the row, ArrowUp and ArrowDown step it one place at a time through every place a row of its kind may take (so a library steps into a group at its edge and out of the other side), Space or Enter drops it, and Escape puts it back. Focus stays on the handle. An `aria-live` region says where the row is at each step ("Volumes, in Manga, 2 of 2"; "Volumes, top level, after Manga") and what the drop or cancel did.
- A New group control takes a name. A group's name can be edited where it is shown. Deleting a group asks nothing and moves its libraries to the top level, where the group was, since no reading data is lost (my call).
- A drop saves; a step never does. The editor sends one save at a time, each based on the revision the last answer gave, so its own quick edits never clash with each other.
- On a 409 the editor draws the current arrangement and says the libraries were changed elsewhere. On another failure it says the change was not saved and keeps the last stored arrangement on screen.
- After a save the sidebar shows the new arrangement without a reload. Nothing shifts under the pointer when a drop saves.

The prototype held the arrangement in the browser and merged the group's libraries on the client; neither carries into the build, which stores the arrangement on the server and narrows by `?group=` there.

## iOS

### Cache

The app stores each server's arrangement with its libraries (a GRDB migration: a table of groups with name and order, and each library's group), so the sidebar keeps its groups offline. `sortOrder` keeps following the position in the status's `libraries`.

### Sidebar

With one Taiyaku server and no other sources, the arrangement sits under Libraries. With several sources, each server's arrangement sits inside that server's section, as its libraries do now (`AppRouter.swift`; the iOS sidebar design of 2026-12-14, §7.1). A group can be collapsed, remembered per device, keyed by server, account and group, and its label opens the group. The compact layout's library chips (`LibraryView.swift`) must still reach every library and every group; how they show groups is the builder's, to be tried on a device.

### A group's view

The app browses a library from its stored catalogue, not from the server (`AppRouter.swift`, `scopedSeries(for:)`; `CatalogStore.fetchSeries(taiyakuLibraryID:)`), which it fills at each refresh by fetching one grid per library with `?library=N` (`TaiyakuClient.swift`, `buildCatalogSnapshot`) and storing each library's own counts and cover (`taiyaku_library_series`). Merging two libraries' rows on the device cannot give a group's tiles the counts the web shows: in a group of Volumes and Raw, one series sits in both with different editions, and the web's group grid counts both together. So the refresh also fetches one grid per group with `?group=G` and stores it the same way, and a new scope carrying the server and the group reads that (my call: exact, at one request per group, and the stored group grids are refetched when the arrangement changes). Search within a group sends `?group=G`, as search within a library sends `?library=N` (`LibrarySearch.swift`).

### Editor

Settings gains Libraries beside Reading Direction (`SettingsView.swift`), one section per Taiyaku server, built the way `DirectionSettingsView` is: the arrangement in an editable list, reordered by dragging, groups made, renamed and deleted, and a library moved between groups from a menu. It saves as the web editor does, with the same 409 handling. When the server cannot be reached the list is read-only and says so. After a save the app applies the answer to its cache and the sidebar redraws.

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
- How the iOS compact chips show groups.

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
