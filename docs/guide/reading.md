# Serving and reading

`taiyaku serve` hands a reader the sidecar, its pages and where you were, over
HTTP. This page covers starting it from the command line, importing and
exporting sidecars, what the web app shows, reading progress in the iOS app,
its trial and unlock, and running the web app from a clone. For the container
image, see [Running it on a server](server.md).

## Serving a sidecar

```sh
taiyaku serve taiyaku.json --addr 127.0.0.1:8484
```

Every path given is imported into an on-disk SQLite library first
(`$XDG_DATA_HOME/taiyaku/library.db`, or `--db PATH`), so reading progress,
notes and hand corrections persist there across restarts.

Every route needs a credential, so give the first account a password before
starting a server: see [The first account](accounts.md#the-first-account).

## Serving a whole library

```sh
taiyaku serve --addr 127.0.0.1:8484
```

With **no paths at all**, `serve` serves every work the library holds — which
is the invocation a scanned library uses, since `library scan` produces works
that have no `taiyaku.json` to name on a command line.

A work with no sidecar file is served from the database and corrected into it:
a hand correction writes the `alignment` and `run` rows and no file, so its
only copy lives there until `taiyaku library export` writes one out.

A work a later scan derives is served without a restart: every two seconds the
server asks whether the library's structure has changed and reads it again if
it has, and it asks at once when a request names a work it does not hold yet.

## Beside Stump

```sh
TAIYAKU_STUMP_URL=https://stump.example TAIYAKU_STUMP_KEY=… \
  taiyaku serve taiyaku.json --addr 0.0.0.0:8484
```

Files that Stump holds come from Stump and the rest from disk, resolved once
at startup and cached beside the sidecar.

## Importing and exporting sidecars

```sh
taiyaku library import taiyaku.json
taiyaku library export go-toubun-no-hanayome --dir ./export
taiyaku library export --all --dir ./export
```

`library import` is the same import `serve` does, without starting a server —
for a library `serve` has already populated, or a one-off migration.

`library export` goes back out again: every document a work round-trips
through, `taiyaku.json` plus its `<stem>.notes/progress/truth/library.json`
siblings — and only the ones there is anything to say: a work with no reading
position, no labelling and no hand-fixed metadata exports two files, not five.
`--dir` gives each work a subdirectory of its own, named for its slug, since
every library names every sidecar `taiyaku.json`:
`./export/<slug>/taiyaku.json`.

An export is not a backup: [Backups and restoring](backups.md) says why.

## The web app

The browser opens on a **library**: a grid of series with a search bar and a
continue strip above it, and `react-router` resolving the routes between the
grid, a series page and the reader itself, besides the settings area, the
proposals inbox and the account screen.

If a cover cannot load, its tile shows a jacket with the title and, when
available, the author. This also works when the cover fails before the web
app starts.

A search runs over the library or group the page shows, every library on `/`,
and replaces the grid with its hits while the box holds a query; an old
`/search?q=` link lands there with its query. Pressing `/` focuses the search
field when it is visible, or floats that same search bar at the top of the page
when scrolled past it or on another library screen without scrolling (`Enter`
opens `/?q=` from another screen, in the library or group that screen's address
names, and clearing the query restores where you were scrolled). While the
search field is focused or a search is active, scrolling past the top of the
page also floats the search bar; pressing `Escape` removes focus from the
search field (without clearing the text) and hides the floating bar until you
press `/` again or scroll back to the top. Search includes alternate titles
and authors. A volume’s title or author can bring up its series only where
that volume is visible to your account in the current library view. Results
are ranked by match quality: exact, prefix, and word-boundary matches appear
ahead of mid-word and separator-ignoring matches; on ties, series titles
rank ahead of aliases, volume titles, and authors.

You can omit spaces and common punctuation: `oshinoko` finds `[Oshi no Ko]`.
Half-width and full-width Japanese text match (`ｶﾞﾗｽ` finds `ガラス`), but
`カ` and `ガ` stay distinct. A query made only of punctuation looks for those
characters. To find a Japanese title by its romanization, the library needs
that spelling as a title or alias.

A comic issue is found by its number with or without the `#`, and with the
zeros its file's name has: `Aquaman 12`, `Aquaman #12` and `Aquaman 012` all
find `Aquaman #12`. A number typed with the `#`, as in `#236`, finds only
titles that have the `#` too.

The sidebar lists the libraries under a **Libraries** heading that leads to
all of them, as the wordmark above it does too, and keeps at its foot the
build's label, then **More** (Proposals, Configuration and Account for an
administrator, and for anyone else the account screen itself), then the theme,
last so that no link sits in the window's bottom-left corner, where a browser
shows a hovered link's address. The label is the build's short commit, with a
`*` when tracked files differed from that commit, or "unknown build", a link
for every account to `/about`. That page shows the commit (linked into the
repository when the build has one), the source link, the OPDS catalog's
address and each format taiyaku writes, with its version and a line saying
what it is, and links on to `/about/licence`, which gives taiyaku's licence,
the fonts', hayro's and the two works it carries, dav1d's, and libarchive's,
each above its full text, under a list of contents linking to each.

The libraries stand in the order your account gives them, and can be put in
named groups, such as Manga and Ebooks (see
[Arranging your libraries](#arranging-your-libraries)). A group has a heading
of its own in the sidebar, and its name opens `/?group=G`, one page for all of
its libraries together: the grid, the Continue strip and search cover the
group alone, and a series in two of its libraries is drawn once. The rule
after the name hides the group's libraries and shows them again. Which groups
are hidden this way is remembered on this device, for each account. The name
of one that holds the library on the page is drawn in the accent color. A group
holding no library you can see is left out of the sidebar.

For administrators, **More** counts open proposals and
[align suggestions](libraries.md#align-suggestions), and always excludes weak
proposals, regardless of the inbox filters. After an
[acceptance](libraries.md#proposals), the web app shows the update status
in Proposals and while browsing the library. The reader itself stays
clear of these notices.

If a Library switch stalls, press **Escape** to stay on the current Library.
Select the destination again to retry without waiting for the abandoned
switch to finish.

A page's **View** button holds the browse preferences that act there — layout,
edition selector, panel, cover size and reading progress on a series page, the
continue strip, reading progress and cover size on the library. On one
library's page and on a series page it also holds
[Reading direction](#choosing-the-reading-direction), which is your account's
and not the browser's. The reader's own chrome has a `Library` button for the
way back out.

A part-read volume or book shows how far you are through it: a thin line at
the foot of its cover, filled with the accent colour to the share you have
read. It appears in Continue, the library grid, a series page's volume list
and search results. Unread, finished and suggested covers carry no line. A
series tile says how many of its volumes are finished ("5 volumes · 2 read",
and nothing about reading when none is). The share follows what the reader
shows for the edition the cover opens: for a comic, your page and its share of
the edition's slots (a joined spread counts two); for a book, the share of its
text. A book scanned before this was added shows no line until its next scan.

Continue's caption says where you are: "Vol. 4 · 62%" for a book, "Vol. 3 ·
page 19" for a comic, and "Vol. 2 · Up next" for a volume suggested because
the one before it is finished. A comic issue has its number there instead
("#236 · page 3"), unless its series holds issues of several titles, where the
title above the caption says which it is. Any other work with no volume number
drops the "Vol. N · " part ("45%"). On a very small cover the volume or issue
part is dropped first. Two settings in **View** control this. **Continue strip**
is Off, Covers (the strip without the line and the place words) or Progress (the
default). **Reading progress** is a checkbox, on by default, on the Library's and
the series page's View; it turns the grid's and the series page's lines, and the
series tiles' count of finished volumes, on and off. It also gates the lines on
search results, and it does not touch Continue, which follows its own Continue
strip setting. On a series page's "All editions" view a cover draws a line only when
the edition it shows is the one that opens. For an account limited to some
libraries, the percent counts only the pages that account can see.

Marking a part-read volume as unread can leave it in Continue as "Up next":
the volume before it is finished, so it comes back as the suggested next
volume.

You can select covers to mark works read or unread on the library page (the
Continue strip, the library grid and search results) and on a series page's
grid layout. On a device with hover, hovering a cover reveals a hollow ring in
its top-left corner that selects that cover and enters Select mode; on any
device, the **Select** button beside **View** toggles Select mode on. While
selecting, every selectable cover shows an empty ring or a checked circle, and
clicking, tapping or pressing **Space** or **Enter** on a cover toggles it
instead of opening it. **Shift-click** selects every cover between the last
toggled cover and the clicked one within the same list (Continue, the library
grid or search results, or the series grid); when series and standalone books
are kept apart on the library page, a range runs through series first and then
standalone books. Leave Select mode by pressing **Select** again, pressing
**Escape** (once any open popover, panel or drawer is closed), deselecting the
last selected cover, or leaving the page.

**Mark as read** writes your reading position at the end of the edition each
selected work opens in, leaving any other editions' positions alone, so
finished works leave Continue and a series' next unread volume can show there.
**Mark as unread** clears your saved positions across every edition of each
selected work. Selecting a series tile applies the action to every work in that
series visible in the current library scope, respecting your account's
library grants and any `?library=` or `?group=` filter. Neither action touches
notes or another reader's positions. A next-volume suggestion in Continue has
no saved position of its own yet — it appears only because the previous volume
is finished — so marking it unread has nothing to clear and leaves it visible;
marking it read finishes it so the volume after it, if any, can appear instead.

A volume's `i` panel has the same two actions at its top, for that volume
alone: in Continue, on standalone books in the library grid and in search
results, and on its series page's grid layout. Only what applies is shown:
**Mark as read** unless the volume is finished, **Mark as unread** unless it is
unread, so a part-read volume has both. They need **Panel** set to show the
`i`.

A book opens in pages, two side by side if you have chosen that. A page is as
tall as the window, or in vertical text as tall as its lines are long.
**Page turning** in the reader's top bar changes to one long scroll and back,
and so does **Reading** in the settings, which the gear opens. The browser
keeps your choice for every book. A scroll it saved before books opened in
pages is changed to pages once; choose scroll again and it stays. The bars are
drawn over the page and can cover its first and last lines while they show.
The text does not move.

In vertical text, the reader keeps the selected Latin typeface and uses
bundled Japanese glyphs where that face has none. Publisher Default and the
serif choices use Shippori Mincho B1; the sans-serif and monospace choices use
Zen Kaku Gothic New. The explicit Japanese choices and horizontal text keep
their usual fonts. If a font finishes loading during a vertical Slide page
turn, the reader lands on the intended passage and saves that page. A second
turn during that Slide counts from the intended passage after reflow.

Looking up a word can shift the text to keep the word visible beside the
panel. That shift, including any reflow as the lookup font loads, leaves your
bookmark where you were reading. If you scroll the text, turn a page, or go
to a different place with the panel open, the reader keeps and saves your
new position even if the font is still loading.

If another device or browser tab saved a place you have not seen — in this
edition or as a newer position or finish in another edition of the volume —
while the reader is open, your next save keeps the server's position and shows
the banner on the web or offer pill in the iOS app (`Continue from page …`,
`Continue from …%`, `Continue from page … (<edition>)`,
`Continue from …% (<edition>)`, `Continue in <edition>` for cross-media
non-finish offers on the web, or
`Finished on another device. Go to the last page`). While the offer is open,
nothing is saved; choose it to go there without overwriting the server
(switching editions — and comic or book mode when a volume holds both — to
open the offered place), or close it, turn a page, start a fresh scroll in
scroll mode, or move to the next volume to stay where you are and save your
place instead. On the web, the banner also comes when an administrator opens an
edition from **Read** on `/works/<slug>`
([where it stands](libraries.md#placing-and-splitting-chapters)) while a newer
place of theirs is in another edition: the reader opens at their place in the
edition chosen, or at its start, and the banner offers the other place when
they turn a page. If that turn reaches the end of the volume, the web saves the
volume as finished and shows no banner.
When you open a volume on iOS that was newly finished on
another device before this device knew, the same finished offer appears on
the landing page; choosing it or closing it before moving sends nothing, and
volumes already known to be finished reopen silently. When a volume is marked
unread elsewhere, an open reader resends its current place automatically on
the next save, whereas an offline waiting turn in a closed iOS reader is
dropped when it reconnects.

In the series header, an administrator can open **Cover** and choose
**Upload cover** or **Replace cover** to set artwork for the series.
Choose **Reset to volume cover** to return to automatic series artwork.
When the series is filtered to one library or group, the fallback comes from
that library's or group's volumes.

In a volume's details, an administrator can use **Cover** to edit the whole
work's cover or choose an edition when the volume has multiple editions.
If the only edition has its own override, choose that edition and select
**Reset to built-in** to remove the override and return to whole-work controls.
If the same book appears in both Continue and the grid, its cover controls
reflect your edits in either panel.
For automatic series artwork, volumes with no cover are skipped when another
volume has artwork. An explicitly selected cover volume keeps precedence.

### Choosing the reading direction

A comic opens right to left unless something says otherwise. To change that for
your account, open **View** on a library's page or on a series page and set
**Reading direction**:

- **Right to left** or **Left to right** goes for every comic in the library or
  the series.
- **Automatic** makes no choice there, so the next rule below decides.

While you read a comic, `d` turns the pages the other way and stays on the page
you are on. It turns the whole series, not just that volume, and saves the new
direction as the series' choice. A book that is in no series is turned alone. On
the web `d` is the only control such a book has, and it has no **Automatic**: only
the iOS app can clear its choice.

The first of these that applies decides which way a comic opens:

1. The choice for its series or, for a book in no series, its own, set with `d`
   or in the iOS app.
2. The choice for the library that holds it. If it is in several of your
   libraries and their choices differ, none of them counts.
3. Left to right, if the comic is made of PDFs and any of them does not declare
   that it reads right to left, or if its sidecar says left to right.
4. Your account's default, which is set in the iOS app.
5. Right to left.

The choices are kept on the server, so they hold in every browser you sign in
with and in the iOS app. The app does not have rule 3, so a PDF may open the
other way there. **Reset** in **View** leaves them alone, and text books are not
affected.

If a choice cannot be saved, the menu goes back to what is stored and says
"Reading direction not saved." If it was a direction for a series, or for a book
in no series, the books it covers still open that way until you reload the page
or a later choice is saved, and each says that it was not saved.

### Scrolling through the pages

**Scroll through the pages** opens on the web at your page. A page that has not
loaded yet is a blank space, about as tall as a page usually is, and your page
stays where it is while the pages around it load, until you scroll. The pages
near the one on screen are fetched first and then the rest of the volume, so on a
slow connection a quick scroll can reach pages that are still blank. If you
scroll back up into a blank page, what is below it can move when it loads. In
Safari a wheel or **Page Up** can stop short on the way back as pages above load,
and a short scroll back from the end of the volume can jump to the end again;
scroll again to go on. In Safari before version 27 the whole volume is fetched at
once. A page that fails to load keeps its space.

### Lining up two editions

In **One page**, flipping with **Space** or `1` to `9`, and in **Compare
editions**, the other edition's page is scaled and moved so its art sits on
the art of the page being read, which is drawn as always. The browser
measures each pair of pages itself, a moment after you stop on a page, and
keeps what it measured, so this fetches small copies of the other edition's
pages while you read. A pair it cannot match (a nearly blank page, or pages too
unlike) is drawn with the usual correction for that pair of files, or as it
is; a wide page or a joined spread is drawn as it is. Zoomed in One page, a
flip onto a lined-up page keeps the same view, since its art is where the
other page's was, unless
**Settings**, **Zoom**, **on swap** is **reset**. **Two pages** and **Scroll
through the pages** are drawn as they are. **Settings**, **Page matching**,
turns it off. Page matching needs **Prefetch**, which decodes each page before
showing it: with **Prefetch** off, both editions are drawn as they are.

The iOS app lines pages up in the same way when you switch editions in **Single
Page** and in **Compare Editions**, and measures them on the device. Switching
editions there always resets the zoom. **Settings**, **Reader Defaults**,
**Page Matching** turns it off.

### Arranging your libraries

**Libraries**, the first section of the account screen at `/account`, holds the
order and groups of the libraries in your sidebar. Each account arranges its
own, and each change is saved as you make it.

- **Move** a library or a group by its handle: a library's ⠿, or anywhere
  along the strip down the left side of a group's box. Drag it with a mouse or
  a finger, or focus it and press **Space** or **Enter** to lift the row, the up
  and down arrows to step it from place to place, and **Space** or **Enter** to
  drop it. **Escape** puts it back. A screen reader's press on the handle does
  as **Space** does. A library can stand in a group or at the top level, a group
  at the top level alone. The page does not scroll by itself while a row is
  dragged near the window's edge.
- **New group** adds an empty group at the end, under the name in the box
  beside it.
- **Rename** a group by editing its name where it stands, then pressing
  **Enter** or leaving the box. **Escape** brings the old name back.
- **Delete** removes a group without asking, and leaves its libraries at the
  top level where it stood. A bookmark to the group's page then opens on "No
  such group".

A group needs a name of at most 100 characters that no other group has, and
`Manga` and `manga` count as the same name. A name that breaks this is not
saved, and the line under the list says why. After **Enter** the text stays in
the box to be mended; leaving a group's own box brings its old name back.

A line under the list says what became of the last change. If the arrangement
was changed on another device first, or an administrator has taken one of the
libraries away, yours is not saved: the list shows the arrangement as it is
now, the line says "These libraries were changed elsewhere, so this shows them
as they are now.", and you make the change again. After "This change was not
saved", the list is back at what was last saved. If the server had stored the
change and only its answer was lost, the list then shows the change after all
and the line says "Saved."

The iOS app takes the same order and groups at its next refresh, or when you
open its **Arrange Libraries** screen, and arranges them too: see
[Libraries in the iOS app](#libraries-in-the-ios-app).

### Moving between volumes

At the last page of a comic or book, try to turn forward once more. If there
is a next volume, the reader shows a pill naming it. Repeat the same action
after a short pause, or activate the pill directly, to open that volume.
At the start, turn backward the same way to open a previous volume at its
end, if there is one. Going forward uses a saved place in the next volume
if the reader can match it. A [comic issue](libraries.md#comic-issues) leads to
the next or previous issue of its title in the same way, or to its neighbour in
its directory's reading order.

The reader carries the edition you are viewing when that volume has it.
Otherwise it uses the saved edition or a default edition the current reader
can open. The current volume stays visible while the other opens. Moving on
can mark the current volume finished if its ending is visible, including both
pages of a comic spread or a book's closing illustration. You can still move
on if the ending fails to load. Choose **Cancel** or press Escape to stay
where you are. If the next volume fails to open, choose **Back to Vol. …**
to keep reading, **Try again**, or go back to the series or library.

## Libraries in the iOS app

On a wide screen such as an iPad's, the sidebar lists a server's groups and
libraries under **Libraries**, or under the server's name if you have added
other sources too, including the **Local Imports** that importing a file
creates. A group's libraries are indented under it. Tap the name of a server or
a group to show everything in it, and the chevron after the name to collapse or
open it. Each device remembers what you collapsed. While the library you have
open is hidden that way, the name it is under is drawn in the accent color, as
a server's name is while you have everything on it open. An OPDS source with
more than one library is a section of the same kind, unless you browse it live:
then it is a single row, which opens the server's own lists.

On a narrow screen such as an iPhone's, each library is a chip above the
covers, in the order of the sidebar. Groups have no chip there, as they made the
row hard to follow: you open a whole group in the sidebar of a wide screen. A
group you have open stays open when you make the window narrow. The row scrolls
to the chip of what you have open.

If you have added other sources too, the row has a chip for each source instead,
after a first chip named **All**. Tap a source's chip and choose **All in** that
source, or one of its libraries, whose name then follows the source's on the
chip. A source with a single library, or with none to list, such as
**Local Imports**, has no menu: its chip opens everything in it. The first chip
is a menu too, of **All Libraries**, which goes back to everything, and of each
source.

A group with no library in it is left out of the sidebar. A search started in a
group stays in it until you choose **All Libraries**: above the results on a
wide screen, and on a narrow one the first chip, or its menu if you have more
than one source. On a narrow screen the heading over what the search finds names
the group, and so does the message if it finds nothing. A series opened from a
group lists the volumes of that group's libraries.

To arrange them, open **Settings** and tap **Arrange Libraries** in the
**Library** section. Each server has its own list.

- Drag a row by its handle. A group moves with its libraries. A library dropped
  above the thin line that ends a group is in the group, and one dropped below
  it is not. An empty group has a taller space to drop into, and a library
  dragged down onto that space lands in the group.
- Or tap a row's **⋯** and choose **Move Up** or **Move Down**. A library's menu
  also moves it into or out of a group.
- **New Group** asks for a name, and **Save** adds an empty group with that
  name at the end. A group's **⋯** has **Rename** and **Delete Group**, which
  asks nothing and leaves its libraries where the group stood. A group's name
  follows the same rules as on the web.

Each change is saved as you make it, and the bar at the bottom of the screen
says what became of it. With more than one server it begins with the server's
name. A change that was not saved stays in the bar until your next change on
that server, or until a later one on another server is not saved either.
Without a connection to the server, or on a server too old to hold an
arrangement, the list can be read but not changed. Offline, the sidebar keeps
the groups, and the chips and their menus the order, that the app last read from
the server.

If the group you have open is deleted or left without a library, the app goes
back to everything: **All Libraries** in the sidebar, or the **All** chip on a
narrow screen.

## Reading progress in the iOS app

The iOS app draws the same line on part-read covers as the web app, in
Continue, the library grid, search results and a series page's grid and list.
Series tiles count finished volumes the same way, and Continue's caption reads
the same, such as "Vol. 4 · 62%", "Vol. 3 · page 19" or "Vol. 2 · Up next". A
file you imported into the app says only "45%", "page 19" or "Up next", because
its volume number is only the order in which the app imported it.

Two settings in **Settings**, under **Library**, control this. Both are stored
on the device, apart from the web app's. **Continue** is Off, Covers (without
the line, your page or percent and "Up next") or Progress (the default).
**Reading Progress** is on by default. Turning it off hides the lines in the
library grid, search results and series pages, the series tiles' "· N read",
and on series pages the finished checkmarks, "Completed" and your page or
percent. It does not change Continue.

Continue shows the volumes you are part-way through, and the next volume of a
series once you finish a volume of it or mark one as read. The card of the next
volume says "Up next" and has no line. What comes up is the volume after the
furthest one you have read, so a volume you skipped stays skipped. To go past
the suggested volume without reading it, press and hold its card and choose
**Mark as Read**: the volume after it comes up, if there is one.

What you read elsewhere counts too, such as in the web app. After each refresh
of a Taiyaku server the app asks for the server's own Continue list and puts it
together with what you read on this device, the latest first and 20 volumes at
most. The new cards come up a moment after the refresh, and stay when you are
offline. What you read or mark on this device counts at once. For an OPDS source
or a file you imported, Continue goes only by this device.

It can still differ from the web app's Continue:

- The server lists its 20 newest volumes, whatever library they are in. On the
  page of a library or a group, Continue shows those of them that belong there,
  and what you read on this device.
- A volume that you read to its end on this device and began again elsewhere
  comes up once you have opened it here.
- A volume that you read to its end on this device and that has gained chapters
  since, such as a series kept as one book that grows, comes up only once you
  have turned a page of it here.
- A part-read volume that you have opened on this device keeps the page or
  percent it has here, also when you read on elsewhere, until you open it again.
- When the server's list is full, a volume that you began on this device and
  finished elsewhere can stay until you open its series.
- A series you have open in the reader is brought up to date by the next
  refresh.
- An older Taiyaku server gives the app no list that it can use. A series you
  have read only elsewhere then does not come up. For the 20 series you read
  last on this device, each refresh still counts what you read elsewhere.

A part-read volume you have only read elsewhere shows the server's place: as a
line on a standalone book or comic in the library grid, and as a line and a
page or percent in Continue and on a series page. The grid never shows a page
or percent, and a series tile never has a line. Once you open the volume on
this device, it shows this device's position. A book the server has not scanned
since the server gained reading progress has no server place, so it shows no
line for reading done elsewhere until it is scanned again.

## The trial and the unlock in the iOS app

This is about the version for the App Store, which is not out yet. A copy built
from source has no trial and no lock: it opens every book.

Before you add your first source, the Library and **Sources** screens say that
the app is free for 7 days, what it costs after that, and that the trial has not
begun. If the trial has ended by then, they say that instead. **Learn More**
there opens the screen with the offer. That screen also comes the first time you
tap a book. It offers two things:

- **Start 7-Day Trial** is free and opens every book for 7 days. They begin when
  you start the trial, not when you install the app. You can start it once.
- **Unlock** is a single payment; the button shows the price where you are. You
  keep it for life. It is not a subscription.

After the trial, tapping a book brings up the same screen without the trial.
Only reading locks. Your libraries, sources, downloads, marks and places stay,
and you can go on browsing and downloading. **Not Now** closes the screen. A
book you have open when the trial ends stays open until you close it.

Starting the trial and buying the unlock need a connection. After that, reading
works offline as before. If a purchase needs someone's approval, as a child's
can, the app says that it is waiting and unlocks by itself once it is approved.

The first section in **Settings** is **Trial and Unlock**, which says how many
days are left and what the unlock costs, and offers it during the trial too.
Once you have the unlock, the section is named **Lifetime Pass** instead, and
the next time you open Settings it stands near the end, above **About**. Until
then, two more buttons are there and on the screen itself:

- **Restore Purchases** finds an unlock you have already bought, for example on
  another device. Usually you don't need it: the app looks by itself each time
  it starts and when it offers you the unlock. Both devices have to use the same
  Apple Account for the App Store. The unlock is not shared through Family
  Sharing.
- **Redeem Code** takes a code that unlocks the app for free. You can also
  redeem the code in the App Store.

The trial and the unlock belong to your Apple Account, so both are still there
after you delete the app and install it again. If Apple refunds the unlock,
reading locks again, unless your trial is still running.

## Running the web app from a clone

The container image ships the web app built. From a clone, build the
WebAssembly binding first, then run the reader against `serve --db`. The
binding is generated and gitignored, but install order does not decide whether
`taiyaku-wasm` resolves: `taiyaku-wasm` is a `link:` symlink, and pnpm creates
it whether or not `pkg/` exists yet, dangling until it does. The symlink is
live — it reads through to whatever `pkg/` holds at the moment something
follows it, not to whatever was there when it was created. Build first anyway,
because `pnpm run dev` and `pnpm run build` follow that symlink as soon as
they start: `pkg/` needs to hold the real package by then, not by the time
`pnpm install` ran — see `web/README.md`, "The WASM dependency":

```sh
./scripts/build-wasm.sh          # generates crates/taiyaku-wasm/pkg
pnpm -C web install --frozen-lockfile

taiyaku serve --db taiyaku.db --addr 127.0.0.1:8080
pnpm -C web run dev              # http://localhost:5173
```

`pnpm -C web run dev` proxies `/api` and `/opds` through to `serve` rather
than the server enabling CORS — CORS would be a production-facing change made
for a development convenience. The proxy target defaults to
`http://127.0.0.1:8080`, which is why the `--addr` above is 8080 and not the
8484 used earlier on this page; set `TAIYAKU_SERVE` to point it somewhere
else.
