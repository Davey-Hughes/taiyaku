# Taiyaku iOS

Native iOS (iPhone and iPad) manga reader client for `taiyaku serve`, OPDS 2.0 / 1.2 servers (Komga, Stump), and local CBZ archives.

The app isn't on the App Store yet. To use it now, build it on a Mac with Xcode (see [Prerequisites](#prerequisites)) and [install it on your own iPhone or iPad](#install-your-own-build-on-an-iphone-or-ipad-free-apple-id); a free Apple ID is enough.

For help, open Settings → About → Support.

## Search the library

Type in **Search library** above the cover grid. Search starts in the selected library, group or source. Tap **All Libraries** above the results to widen the same search, even when there are no matches; in a narrow window with 2 or more sources, it is in the menu of the first chip. Tap **This Library**, **This Group**, **This Source**, or the chip of the original library to narrow it again; in a narrow window with 2 or more sources, use the chip of the original source, whose menu has its libraries. A group has no chip: in a narrow window the heading over the results, or the page without matches, names the group that is searched. Once widened, clear the search to return to the group. Clearing the search returns to your original library, group or source, Continue Reading and previous media filter.

With multiple sources configured, **All Libraries** search gives each matching source its own row with a result count. Swipe across a long row or tap **Show Grid** to expand that source. Tap **Show Row** to collapse it. The same title from two sources appears in both rows.

Online Taiyaku search uses the same matches and relevance ranking as the web library for your account and library or group, including alternate titles, volume titles and authors. Cached results can appear while the server answers. If some server matches aren’t in the app’s catalog yet, tap **Refresh Library** in the search results.

You can leave out spaces and common punctuation (`oshinoko` finds `[Oshi no Ko]`) and use either half-width or full-width Japanese (`ｶﾞﾗｽ` finds `ガラス`). `カ` and `ガ` stay distinct. Searching by romanization requires that spelling in the catalog.

Local imports, OPDS and offline Taiyaku search use titles and authors already cached in the app, ranking matches by quality with the same rules as the web library. In a selected Taiyaku library or group, cached volumes are searchable only if the app knows they belong to that library, or to one of that group's. Older servers supplement cached results with up to 20 series and 20 standalone books and may return a shared series when the matching volume is outside the selected library.

A search of everything or of a whole OPDS source also asks the OPDS server, if it has a search (Komga and Stump do). What it finds and the app has not saved comes after your own results, with a small cloud on the cover. That can also be a new volume of a series you have. A comic or PDF that the server offers only as a download is left out. Tap a series to see its books on the server, or a book to read it. A book that you open, here or in the catalog browser under **Sources**, is saved with its series, so it keeps your place and appears in **Continue Reading**. At first it is in no library of its source, and it stands by itself if the server's answer does not say which series it is in. The next refresh that reads only what changed and comes to its series puts it in its place, and so does the next complete full read (see [What a refresh reads](#what-a-refresh-reads)). If you open it from the list of a series, the volumes in that list that the app lacks are saved too: those on screen and, if no refresh has found the book yet, those on up to 20 further pages. If the app has the book in another series already, it saves no others. A source that is browsed live has no refresh to put a book in its place. There it goes into its series when you open it from the list of that series. If you have changed the server's address, a book that you open before the next refresh can appear twice until then, and the whole series if you open it from the list of its series.

A search of a single OPDS library uses only what the app has saved, because a server searches all its libraries at once and does not say which one a result is in.

The page of a source that is browsed live has a search of its own, which shows the server's whole answer as one of its lists. A search of everything asks such a source as it asks any other OPDS source, and shows of the answer only series and books that the app can read (see [Browsing an OPDS source live](#browsing-an-opds-source-live)).

## Browsing OPDS libraries, sorting, and filtering

OPDS servers that expose multiple libraries (such as Komga) become first-class browsable scopes alongside Taiyaku libraries:

- **Collapsible sidebar sections (iPad and large windows):** An OPDS source with 2 or more discovered libraries appears as a collapsible sidebar section of those libraries; one with 0 or 1 library stays flattened as a single source row, and so does one that is [browsed live](#browsing-an-opds-source-live), whatever libraries its server has. When a refresh leaves a source with only the open library, that row is the selected one, and the library stays open. Beside other sources, a Taiyaku server's libraries and groups are a section of the same kind; the only source's are listed under **Libraries**. A section's name opens every library of its source on one page, and its chevron collapses it. Expansion state persists per source in `UserDefaults`. A Taiyaku server starts expanded, and an OPDS source too, unless it has more than 5 libraries beside other sources.
- **Compact chips (iPhone):** On compact widths with 2 or more sources, the row is the same on every page: a first chip named **All**, then one chip for each source. The first is a menu of **All Libraries** and each source. The chip of a source with 2 or more libraries is a menu of **All in \<Source\>** and those libraries, and reads **Source · Library** while one of them is open; the chip of any other source, such as local imports or one that is browsed live, opens the source. A checkmark is at the open choice. With one source there is no menu, and each library has a chip after **All**. Taiyaku libraries stand in the order of the arrangement, with no sign of their groups: beside sources and libraries, groups were confusing. A group opens from the sidebar of a wide window and stays open when the window gets narrow; its source's chip is then lit, or none with one source. The row of chips scrolls to the open page's when it appears, when another page is opened, and when its width or the text size changes. With one source, if that chip is in view, it stays so as a search turns **All** into **All Libraries** and back.
- **Scoped search and media chip:** Search scopes cleanly to the selected OPDS library, on the device only, and widens with **All Libraries** (see [Search the library](#search-the-library)). The media filter chip for comics and manga is labeled **Comics & Manga**.
- **Universal Sort & Filter menu:** The Library toolbar offers sort and status controls across every non-search scope and suspends the menu while searching or selecting local imports for deletion.
  - **Sort order** (persisted in `UserDefaults`): **Default (Server Order)** is available inside Taiyaku libraries and groups; OPDS libraries, sources, and **All Libraries** offer **Title (A–Z)** (the effective fallback when **Default** is saved), **Title (Z–A)**, **Recently Added / Updated**, and **Most Unread**.
  - **Status filter:** **All**, **Unread**, **In Progress**, and **Downloaded** work across Taiyaku, OPDS, local, and combined views.

## Browsing an OPDS source live

The app usually reads the whole catalog of an OPDS source and keeps a copy of it (see [Refreshing an OPDS source](#refreshing-an-opds-source)). For a source that is browsed live, **Library** shows the server's own lists instead. The app never reads such a catalog in full, not in the background either. This is meant for a server with which the full read finds nothing or never ends, and works with any whose lists the app can open.

1. In **Sources**, tap **Add OPDS Server** and enter the address and, if the server needs it, the sign-in. For a source that you have, long-press it and choose **Edit Source**.
2. Turn on **Browse Live** and save. Saving asks the server for nothing.
3. In **Library**, choose the source in the sidebar, or by its chip in a narrow window.

When you switch a source that you have, every series in which you have read or downloaded nothing leaves **Library** as soon as you save. The other series stay whole, with your places, downloads and reading directions, and so does one of which a volume is open or being downloaded. The source's libraries go, but a series that stays keeps the direction it had from its library. The reading directions chosen for the libraries themselves are kept, and count again once you have a copy again.

To have a copy again, turn **Browse Live** off and save. The app reads the whole catalog at once, and what you had saved keeps its place.

- **The page:** It shows what the server lists, in the server's order, with tabs where the server's first list has them and **Load More** where a list has further pages. It has no covers in a grid, no sorting, no filters and no read marks. Pull down to ask for the list again. The first list stays as it was, with the pages loaded so far, while you read a book, open a list on top of it or search. When you come back to it, also from another page or another app, the app asks for it again if it is at least a minute old. Nothing shows that, and nothing is said if it fails. The app does not do it while you stay on the page. It does not do it either if you have loaded further pages, because the list would get shorter. Pull down then to see what is new.
- **What is saved:** A book has a button **Read**, **Download** or both, as far as the server offers them, and either one saves it. It appears in **All**, keeps its place, and is in **Continue Reading** while you are in the middle of it, or as “Up next” when it is the first one you have saved after those you have read, even if the server has others between. Each time the app starts, it removes the series in which you have read and downloaded nothing. A book that you left on its first page does not count as read. To let a series go, delete its downloads and mark its volumes as unread. It goes at the next start.
- **The next volume:** If you open or download a book from the list of its series, the app saves the other volumes in that list too, so that you can go on to the next one at the end. Those on screen are saved at once. The app then reads up to 20 further pages while you read. What the first of them with anything new brings is offered at once, the rest when the app is through. If the list is longer, tap **Load More** before you open a book: the app saves what you loaded and reads on from there. If it has the book in another series already, it saves no others. From any other list, or from a search, the app saves the book alone, and at its end offers the next one that you have saved, even if the server has others between. If neither the book's entry nor the list tells its series, it stands by itself. Open it from the list of its series later, and it moves there with its place and download.
- **Changes on the server:** The app does not look for them by itself. When you open or download a book from one of the server's lists, it takes over a new address or cover of that book. From the list of its series it takes over its title and number too, and all of that for the other volumes it reads there. Other lists can write titles in another way, which would change the order of the volumes, so from those only a book that stands by itself gets a new title. A volume that the list no longer has stays.
- **Saved in Library:** From the first saved book on, this row stands above the server's lists, with the number of saved series. It opens them as a usual page of **Library**, with Continue Reading, sorting and filters, but without a search. The row is there too when the server cannot be reached, above the message and **Try Again**, so you can still read what you have downloaded.
- **Search:** The page has a search field if the server has a search, which the app knows once the first list has loaded. It searches the whole server, whatever tab is open, and shows the whole answer in the server's order, with **Load More**. **All Libraries** searches everything instead: it is above the results in a wide window, and in a narrow one it is the first chip or, with 2 or more sources, in the menu of the chip **All**. **This Source** in a wide window, or the source's chip in a narrow one, leads back, and the words stay. If you choose a live source of which the app knows no search, the search ends and you see its lists.
- **All:** Pulling down refreshes the other sources only. With nothing but live sources, or these and local imports, there is no refresh button. If then nothing is saved either, **All** says that books you read or download from a source that is browsed live appear there, and with a single live source has a button that opens it.
- **Sources:** The row says “Browsed live” in place of the time of a refresh. After **Test Connection** it says what came of that, until the source's first list loads again. It has no refresh button, and its menu has no **Refresh Catalog** and no **Read Everything Again**. **Browse OPDS Catalog** goes to the source's page in **Library**.
- **A new address:** If you change the address of the source, a saved book keeps the old one at first. From **Continue Reading** or **Saved in Library** it then opens only if it is downloaded or the old address still answers. Open it once from the server's lists, and it opens from **Continue Reading** and **Saved in Library** again, with its place. The covers of saved series can be missing until you open a book of theirs from the list of the series. If the server names its books only by their address, opening a book saves it once more, as a new one, and from the list of its series the whole series. The next volume can then be an old one that no longer opens. To avoid that, first switch **Browse Live** off, let the read finish, and switch it on again: a full read can recognise such books (see [Refreshing an OPDS source](#refreshing-an-opds-source)).

## Read and unread marks

A long press on a card in Continue Reading opens the volume's menu, whatever source it is from, with both marks and **Go to Series**, which a standalone book does not have. After **Mark as Read** the volume leaves the row, and the one after the furthest volume read in its series comes up as “Up next”, if there is one (see [Reading progress in the iOS app](../../docs/guide/reading.md#reading-progress-in-the-ios-app)). After **Mark as Unread** it leaves too, but comes back as “Up next” if it follows the furthest volume you have read. On a Taiyaku server it comes back only with the next refresh if you finished the volumes before it only elsewhere, and it sometimes stays (see the last point below). For a Taiyaku server the row also has the volumes that the web's Continue lists, as of the last refresh, so what you read elsewhere comes up too.

For Taiyaku sources, read and unread marks sync with the web library through `POST /api/library/marks` and the server's finished counts on series and work cards:

- Marking a volume **Read** or **Unread** updates each series tile's “N read”, checkmarks, Continue Reading and **Download Unread** immediately, queues the mark while offline (collapsing rapid toggles to the latest action), and flushes queued marks before any pending page-turn `PUT` or catalog/series refresh.
- Volumes marked **Read** on the web show as completed and are skipped by **Download Unread** after a library or series refresh without opening each reader. Volumes marked **Unread** on the web clear synced local progress across all editions while leaving unsynced offline turns for conflict resolution.
- In-progress volumes offer both **Mark as Read** and **Mark as Unread**. On older Taiyaku servers without `/api/library/marks`, the app falls back to legacy progress updates: **Mark as Unread** then sets the volume back to its first page as an unfinished one, so it stays in Continue Reading, or soon comes back, and moves to the front. The same happens to a volume of a series on any Taiyaku server after you change the server's address, until you open the series page or a refresh asks for the volumes of the series. It asks for every series with such a volume in the server's Continue list but for the one in the reader. On an older server, which gives no list, it asks for the 20 series read last on this device but for the one in the reader and those with nothing new to find. On OPDS and local sources, **Mark as Unread** clears all local reading progress for the volume.

## Reading progress on covers

A part-read volume or book carries a thin line at the foot of its cover, and a series tile says how many of its volumes are finished (“5 volumes · 2 read”, or only “5 volumes” when none is) in place of an unread badge. **Settings → Library** has two settings, both stored on the device: **Continue** (Off, Covers or Progress) and **Reading Progress**, which shows or hides the lines in grids and series pages, the “N read” counts and, on series pages, the finished checkmarks, “Completed” and the page or percent. See [Reading progress in the iOS app](../../docs/guide/reading.md#reading-progress-in-the-ios-app).

## Local imports

Local `.cbz`, `.zip`, and `.epub` files imported from **Sources** can be removed individually, in batches, or all at once:

- **Manage Local Imports:** Open **Sources → Local Imports → Manage Local Imports** for a grouped list showing per-item and total storage sizes. Swipe left on an item or long-press it and choose **Delete**, tap **Delete All** on a series header, or tap **Select** to pick multiple items and delete them together.
- **Library and Series Detail:** In **Library** (including **All Libraries** and search results), long-press any local book, comic, or series and choose **Delete** (or **Delete Series** on a multi-volume series). A card in **Continue Reading** does not offer it. While viewing the **Local Imports** scope in **Library**, tap **Select** in the toolbar to remove multiple entries at once. Inside a local series, long-press any volume for **Delete** or use **Select** in the toolbar.
- **Removing the Local Imports source:** Use **Delete Source** (or swipe **Delete**) on **Local Imports** in **Sources** to remove every imported file at once. Deleting the last remaining local import removes the **Local Imports** source automatically.
- **What deletion removes:** Confirming a deletion removes only Taiyaku's copied archive directory, its local reading progress, and—when an entire series is removed—that series's reading-direction override, leaving the original file untouched and allowing it to be imported again later as a fresh copy.

## Refreshing an OPDS source

A source that is browsed live is never refreshed (see [Browsing an OPDS source live](#browsing-an-opds-source-live)). Of this section, only what is said of its **Info** is about one.

The first refreshes of a source read its whole catalog, list by list. Meanwhile the app learns how the server tells of changes. After that a refresh reads only what changed, as far as the server has shown that it tells, and once a week everything (see [What a refresh reads](#what-a-refresh-reads)). To have everything read now, choose **Read Everything Again** in the source's menu in **Sources**, or **Read Everything** in its **Info**.

- A refresh is complete when it was a full read and the app has read every list it knows to hold works, at its turn and without a problem. Only a complete one moves volumes to another series and takes away libraries. The exception is a book that no refresh has found yet, such as one you opened from a search: it also goes into its series with a refresh that reads only what changed. A volume that is gone from the server goes by rules of its own (see [When a removed book goes](#when-a-removed-book-goes)). If a list fails, an entry is malformed or a limit is reached, a full read only adds and updates. The same goes for one that finds nothing at all: if the server really is empty, delete the source. It also goes for one that read a list only after the others, because the server gave no answer at first: in that order a book can seem to belong to another series. If all lists came in the end, there is no notice, because the app knows of nothing that is missing. After three such full reads in a row the source's row in **Sources** and its **Info** say so. Characters that XML forbids, such as most control characters, do not make an OPDS 1.2 list fail: Stump copies them from a book's metadata as they are, and the app leaves them out.
- A volume you have downloaded, are downloading or have read in stays in its series even when the server drops it. A download still opens. To let such a volume go, delete its download and mark it as unread. A later complete refresh then removes it, the second one at the latest. The volume you have open stays too.
- When a server has moved, change the address of its source and refresh: each book keeps its place, page grouping and download. If the catalog names its books only by their address, the app has to recognise them: the title and everything else that the app knows and the new address gives have to agree, and at least one of series, author and page count has to be among it. If only one of the two names a series, the author is not enough; it has to be the page count. Other books show up as new ones. So do all of them if only the path of the server changed, not its scheme, host or port. What you had in a book then stays in its old entry, which the app never joins with the new one, not even when the server moves again.
- A server that the catalog links to can have the same books as your own. Each copy then keeps its own place and download, also while one of the servers refuses, lists nothing or is no longer linked. When the catalog links to it under another address, its books are recognised there in the same way, as long as the library has no others from that address. If you give the source itself the address of a server it linked to, the two copies of a book become one, with the later place.
- When a refresh fails or gets only part of the catalog, a notice in **Library** says what the library has of the source, and why (see [What a notice says](#what-a-notice-says)). Close it and the app does not bring up that kind of problem again until a refresh has gone well or you refresh by hand. A notice that something is missing stays until a full read has gone well, because a refresh of what changed does not look at all that was missed. **Read Everything Again** does that at once. The source's row in **Sources** and its **Info** keep saying it. All three are hidden while the app reads the source, and the row does not say it while the app tests the connection.
- The app also refreshes by itself when you open it, but not a source whose refresh you cancelled less than a day ago. Pull down to refresh at any time.
- Before it refreshes a source by itself again, the app waits 4 seconds for each list and page that the last refresh asked for, which after a full read is about an hour for 1,000 series and 6 hours for 5,000. After any other refresh it waits at least 15 minutes. A list that it had to ask for again counts once. The wait counts from the start of that refresh, or from when it last went on if it had to wait while the app was away. While the app stays open it waits at least a minute.
- If some lists failed, or the catalog could not be saved, the app waits half an hour at most. A list that was only read late does not shorten the wait. If the catalog could not be reached, the app tries again the next time.
- When the app refreshes by itself, it leaves out a source that is being read already.
- When you add or edit a source, the app reads it at once. If the catalog of a new source could not be read, the app tries again when you return to the app, also within the minute after another refresh. If another refresh is still under way then, that can take until a later return.
- While the app reads a source, a line says how far it is: in the source's row in **Sources**, in the **Info** of an OPDS source, in an empty **Library**, and behind the button in the corner of **Library** (see [How far a refresh is](#how-far-a-refresh-is)). This point and the one before it also go for Taiyaku sources.
- The row of a source also says when the last refresh that missed nothing ended, such as “Synced at 14:05”. The time is that at which the app saved what the refresh found; the check for removed books can go on after it (see [When a removed book goes](#when-a-removed-book-goes)). The row says so whether you or the app began that refresh, and still after the app was closed and opened again. If a later refresh fails or misses something, the time stays. After an edit of the source there is no time until a refresh has gone well again. The same goes after an update from a version of the app that did not store the time.
- For an OPDS source, “· Quick refresh” behind the time means that the refresh read only what changed, and “· Checked some series” that it read only some of the series in turn (see [What a refresh reads](#what-a-refresh-reads)). If you cancelled a later refresh, or there is something else to know of the last one, that stands behind the time after another “·” where the row is wide enough for both on one line, and otherwise below it. Below the result of a connection test it always has a line of its own. What went wrong with a later refresh, whoever began it, always stands below.
- Only when you started a refresh from the row of a Taiyaku source and it fails does “Sync failed” stand in place of the time, until the app reads the source again or is closed.
- In both kinds of row, the result of a connection test stands in place of the time until the app reads the source again or is closed.
- In a catalog with several libraries, the app first finds them all and then reads the one you have chosen in **Library**. If you choose another during the refresh and it is still to be read, it comes next, after the one that is being read. Your choice also counts while a book or another tab is open, and when the app refreshes by itself. With **All Libraries**, the whole source or a search of all libraries, the order is that of the catalog. After a complete refresh the library is the same in any order. A library that is read early for this does not make a refresh incomplete.
- When the app reads an OPDS source for the first time, series appear in **Library** while it still reads the rest, in batches at least five seconds apart. You can read, download and mark them at once. The first batch also brings all libraries of the source, so that you can choose one that is still to be read. It is empty until its turn. A book that is in two libraries can move from one series to another at the end, or with the next complete refresh. The rest comes at the end too: books in no series, series of which a part could not be read, and what is only in lists by author, tag and the like or in the lists that the app reads last. With some catalogs that is everything. A later refresh shows what is new at its end, and so can the first one after you have changed the address of a source that already has books in **Library**.
- At the end of a full read, after all other lists, the app makes a few more requests to learn how the server tells of changes. It asks once more for the first page of a list of series that gives dates, at least two seconds after the first time, because some servers give the time of the request as the date. Then it reads the list of the newest books, if the first list of the catalog links to one, up to 10 pages. Each of these requests gets one try of 12 seconds, and none is repeated when the server asks the app to slow down. A wait that the server asked for earlier in the refresh still has to pass first. If one of these requests fails, nothing is missing in the library and no notice comes. If the server does not answer the second request for the list of series, or turns it away with a status such as 401 or 503, the app leaves out the newest books. If the refresh has reached a limit, it leaves out all of these requests. The pages of the newest books count for the wait until the next refresh.
- From this, and from the dates and book counts in the lists of series, the app notes for each source whether the date of a series changes when it gets a new book, whether the counts are right, and whether the list of the newest books has every new book. The next refreshes go by that. If you edit the source, even only its name, the app forgets what it learned and starts again. **Info** in the source's menu shows what it has learned (see [What the app knows of a source](#what-the-app-knows-of-a-source)).
- While a book is open or **Library** is scrolled down, new series wait, even if you have gone to another tab since. They appear when you close the book or go back to the top of **Library**, and at the latest when the read ends. If **Library** is still scrolled down when you close a book or when the read ends, the covers can move.
- If you asked for the refresh, the screen stays on while the app reads an OPDS source. You ask for it by pulling down, with a refresh button, or by adding or editing the source. This has no time limit. When the app refreshes by itself, the screen can go off, until you pull down to refresh or choose **Refresh Catalog** in the menu of the source.
- On iOS 26 and later, a refresh of an OPDS source that you asked for goes on while another app is in front or the display is off. So far this was tried only on an iPad with iPadOS 27.2.1. iOS shows what is being refreshed and how many lists are read, or “Checking for removed books” when only that is left, and wakes the display at the end. If you cancel the refresh in the app, iOS says “Refresh cancelled” at the end, or “Refreshed 1 of 2 sources” if you cancelled only one of two, and how many lists were read. It shows the same checkmark there as after a full refresh, because an app cannot choose another symbol.
- If iOS ends this, or you stop it in iOS's display, the refresh waits and goes on when you return. It then waits again the next time you leave, unless you have refreshed another OPDS source since. To end a refresh, use **Cancel Refresh** in the app (see below).
- A refresh that the app began by itself goes on while you are away only beside one that you asked for, and for as long as that one runs. Otherwise it waits for your return, as does every refresh before iOS 26 and one that iOS does not let go on.
- While a refresh waits, it sends no new request. If iOS cuts off a request that was under way, that does not count as a try, and the app sends it again when you return.
- The spinner of a pull closes when you leave, and the button in the corner of **Library** shows until the end that the refresh is still running (but not while you look at **Local Imports**).
- On your return the app also sends the reading progress that is still waiting, and refreshes your Taiyaku sources if the last refresh is over a minute old. Neither waits for the OPDS refresh to end.
- When a refresh of a Taiyaku source fails, an alert tells you, if you asked for the refresh by pulling down, with the button in **Library**, or by adding or editing the source. In a refresh of all sources the alert comes when the last source is done, and if several have failed, it names only the first of them. It waits while the reader, a sheet, the list behind the button in **Library** or another alert is open. If meanwhile the app has read the source, or you have edited or deleted it, no alert comes. If you started the refresh from the source's row in **Sources**, there is no alert: the row says “Sync failed” and the reason until the app reads the source again.
- If a Taiyaku source loses its connection while the app is away, the app says nothing at first, because it can read the source again on your return. If that goes well, you hear nothing of it. If it fails, or the app does not read the source on that return, the alert comes then, also while a refresh of all sources still goes on. You are told of every source that lost its connection.
- If iOS closes the app during a refresh, the next one starts from the beginning. For a new source that is at the next launch, and the series that the app had already saved stay, also those that had not appeared yet. Anything else that the refresh had read is lost.
- To stop reading one OPDS source, choose **Cancel Refresh** in its menu in **Sources**, tap the stop button in its **Info**, or tap **Cancel** on its line behind the button in the corner of **Library**. VoiceOver then says “Refresh cancelled”. Series that have appeared in a first read stay. A later refresh that you cancel before it saves changes nothing; one that you cancel while it saves keeps what it has saved by then. If it was complete, that can include the removal of books that two complete refreshes in a row did not find, because the app removes those before the save ends. If you cancel while the app checks for removed books, what the refresh found stays.
- The app then leaves that source alone for a day, also after it was closed and opened again, and the source's row in **Sources** and its **Info** say since when. To read it at once, refresh it or pull down, also while other sources are still being read. That read starts at the beginning. If iOS closes the app during it, the day is not waited out: the next launch no longer counts the cancel, and reads the source when its usual wait is over, or at once if it has none.
- When the source's own server gives no answer, the app asks again. The first list, the list of libraries and each further page of a list get three tries, which wait 12, 30 and 30 seconds for an answer, with pauses of 2 and 5 seconds. Any other list gets two tries, of 12 and 30 seconds, with a pause of 1 second. A server that never answers is therefore reported after about 80 seconds, and one that refuses connections after about 7. The requests at the end of a full read, from which the app learns how the server tells of changes, get one try each.
- When the server answers, the app does not ask for that list again, even if the answer is an error such as 401 or 500. The exception is a server that asks the app to slow down (see below). A linked server on another host gets one try.
- After six lists in a row that the server did not answer or turned away, for example with error 401 or 503, the next ones get one try each. After twelve in a row the app stops asking that server.
- If that is the source's own server, the app later asks it for one list again. Before that it waits 15 seconds with the app in front, or with the refresh going on in the background, because a device can need some time after your return to find its network. It goes on with the other lists, unless the server again gives no answer or turns it away.
- A list of the source's own server that still got no answer is asked for again after the others. The app does this in rounds, and begins another only if the last one read at least half of the lists that it asked for again, or if the app has asked for other lists since. If the server gave no answer or turned the app away the last time, a round also begins with the wait of 15 seconds. Only what is missing at the end counts as failed.
- The first list, the list of libraries and the further pages of these two are not asked for again in this way, because the app needs them to tell what the rest of the catalog holds. Some further pages of other lists are not either, because a page read by itself could be judged differently from the whole list.
- When a server asks the app to slow down, with status 429 or 503 and a `Retry-After` header, the app waits as long as it says, up to 60 seconds, and asks once more, or twice if that was still too early. While it reads the lists of one refresh it waits 10 minutes at most, and as long again at most while it checks for removed books. A linked server on another host gets no second try for a list, and neither do the requests at the end of a full read from which the app learns how the server tells of changes.
- A refresh reads up to 20,000 lists and pages, 8 levels deep. A list that is asked for again after the others counts once more; a further try for the same list does not. A linked server on another host gets at most 200 requests. The notice tells you when a limit is reached. The next refresh then reads everything again. Nothing is removed by what such a refresh did not find, not even from the source's own lists: the app does not store which server listed a volume.
- When a catalog has a list of all series, or of its libraries, works or books, the app reads that first. It leaves out the lists beside it that it takes, by their name or address, to repeat those works: "On Deck", "Collections", "Publishers" and the like, as Komga, Stump and Kavita have them. A book that is only in one of those does not appear, not even one that the app sees in the list of the newest books.
- It reads a list of all books beside one of all series last, for the books in no series. They are shown by themselves. In Stump every book is in a series, so there it does not.
- Lists by author, tag, publisher, language, rating, format, shelf and the like, as calibre, Calibre-Web, COPS and BookLore have them, name no series. The app reads them only if the catalog has no list of all books. It knows such a list by its address; where that tells nothing, as in older versions of COPS, it treats the list like one of any other name.
- It also reads any other list last. The lists in it are shown as series, and a book directly in it by itself, unless its entry names a series.

### What a refresh reads

OPDS has no way to ask for what changed. What helps is what the lists of series say of each series: its title, and with some servers a date or a number of books. The app goes by a date, a number or a list of the newest books only after the server has shown that it can be trusted.

**A full read** reads every list. A refresh is one

- until two full reads have counted. One counts if it found books, reached no limit, and missed no list but those of single series;
- when the last one that counted began a week ago or more;
- when you choose **Read Everything Again**, and at each refresh that you ask for while the server has shown nothing that the app can go by;
- after an edit of the source, because the app starts to learn again, and after a refresh that reached a limit;
- when an earlier refresh can have left out a new book that the list of the newest books would hide. That is so after a refresh by that list that did not find each new book in it, after dates or numbers of books that turned out to be wrong if the app would now go by that list, and after a full read that did not count if that list has been right so far;
- when a refresh cannot tell what changed, or the catalog has no lists of series or too many others (see below);
- when too many books seem to be gone at once (see [When a removed book goes](#when-a-removed-book-goes)).

**Any other refresh** reads the lists of series, and then the books of each series that is new there or whose title, date or number of books changed. It also reads the lists beside the series, such as one of single volumes. What it reads besides depends on what the server has shown. The first line that fits counts, with one exception below the table:

| What the server has shown | How it has shown it | What the app reads besides |
|---|---|---|
| The date of a series moves when it gets a new book | Three different series got new books, and the date of each moved | Each series without a date of its own. A date that 50 series or more share does not count as one, nor does 1 January 1970 |
| The numbers of books are right | In the last full read each of them was right, and at least 9 in 10 series had one | Each series without a number |
| The list of the newest books has them all | Three new books came, and full reads found them all in that list, ahead of the first page without a new one | The series of each new book. If the list does not name that series, or the app does not know it yet, one new book leads to a full read |
| Nothing of this | | If you asked for the refresh, everything. If the app refreshes by itself, a tenth of the series, but at least 50: those read longest ago |

- If more than a tenth of the series have no date of their own, and the list of the newest books has them all, the app passes over the line of the dates. By the dates it would read all those series each time. A series whose date changed is read all the same. Each full read that counts looks anew at how many series have a date.
- If the server breaks its word once, for example with a new book in a series whose date stood still, the app no longer goes by that. The server can show it anew from the next full read on.
- A catalog with no list of series, or with too many lists of books beside the series, is read in full each time. Up to 20 are never too many, and neither is up to a tenth of all lists that the last full read asked for, if that read missed nothing. The app asks for each of these lists in every refresh. The exception is a catalog whose list of the newest books has been right so far: while that shows nothing new, the app reads no series that is unchanged.
- If a refresh cannot tell what changed, it goes on with a full read by itself. That is so when the server lists nothing at all, when a book is on a server that the library has no books from, and when the list of the newest books fails, has ten pages of new books or ends before one that the app knows.
- A change that no list of series shows waits for the next full read. That can be a book that was swapped for another, or a new title of a book.
- **A Komga** tells more over OPDS 1.2 (`/opds/v1.2/catalog`) than over 2.0 (`/opds/v2/catalog`). Only the lists of series of 1.2 have dates, and these also move when a book is replaced or removed. Over 2.0 the app can go by the newest books alone, so as a rule it notices a replaced book, or one removed from a series that stays, only in a full read. Choose before you add the source: if you change its address later, its books can show up as new ones.
- **Read Everything Again** begins at once. If the app is reading only what changed, it stops that, or finishes saving it, and goes on with everything, as one refresh with one line and one **Cancel**. If a full read is under way already, that one goes on. If you cancel, or iOS closes the app, the next refresh of the source still reads everything.
- If you ask for a refresh while the app goes through a tenth of the series by itself, it goes on with everything in the same way. A refresh that reads what changed by a date, a number or the newest books goes on as it is, because it is what you would get.

### What the app knows of a source

To see what the app found out about the server of an OPDS source, long-press the source in **Sources** and choose **Info**. Opening it asks the server for nothing. If a refresh ends while it is open, the rows change in place.

For a source that is browsed live, **Info** has only the rows **OPDS version** and **Search**, which it knows once the source's first list has loaded, and says that there is nothing to refresh. The rest of this section is about the other sources.

Most rows say **Yes**, **No**, **Some** or **Not checked yet**, many with a line that says why or what follows. The app never shows as No what it does not know. “Counted” is meant as in [What a refresh reads](#what-a-refresh-reads).

| Row | What it says | Not checked yet |
|---|---|---|
| **OPDS version** | 1.2 or 2.0 | Until the catalog was read once |
| **Last full read** | The day on which the last full read that counted began, and how many series the lists had. A series that is in two libraries counts once | Until a full read has counted |
| **Quick refresh** | **Yes:** a refresh reads only what changed. **Some:** the app can tell only that nothing is new, and new books mean a full read; or it goes by the dates, and also reads each series without a date of its own, which are more than a tenth. **No:** nothing tells the app what changed, so it goes through the series a few at a time when it refreshes by itself; or the series no longer have the dates that it went by, so it reads each one; or it reads everything each time; or the last refreshes could not tell what changed. The line says which | Until two full reads have counted, unless the app can read only part of the catalog or of one that it links to. If the last read was not complete, the line says so |
| **Series dates** | Whether the date of a series moves when it gets a new book. **Some:** more than a tenth of the series have no date of their own. **No** also if the last full read that counted found none with one | Until three different series have got new books, unless a No is clear sooner |
| **Newest books** | Whether the list of the newest books has every new one. The line says whether it also names their series. **No** also if the last full read that counted found no such list | Until full reads have found three new books in it, unless a No is clear sooner. If the app can read only part of the catalog, it does not look at this list, and the row has no line |
| **Book counts** | Whether the numbers of books in the lists of series are right. **No** also if fewer than 9 in 10 series have one | Until a full read has counted, or if it could not read enough of the series to tell |
| **Page streaming** | Whether comics can be read page by page, without a download. **Yes** means at least 9 in 10 of them; for **Some** the line has the numbers | Until a full read has counted |
| **Page counts** | The same for comics whose number of pages the lists give | Until a full read has counted |
| **Series lists** | Whether the catalog has lists of series | Until a full read has counted |
| **Search** | Whether the server has a search that the app can use (see [Search the library](#search-the-library)) | Until the app has read the catalog or searched the server |

- **Page streaming** and **Page counts** are left out if the last full read that counted found no comics, because they say nothing of ebooks. If it found none and lists failed in it, the rows keep what an earlier one found.
- When a full read is due for a source whose refreshes otherwise read less, for example after a week, **Quick refresh** keeps its state, and its line adds “The next refresh reads everything.” It says **No** if the last full read failed or did not count, or if two or more in a row were cancelled or cut off, and the next refresh therefore reads everything again. While that read is under way, the line speaks of this refresh, not of the next one.
- If you ask for everything while no full read is due, **Quick refresh** stays as it is during that read, because your request says nothing of the server. If you cancel it, a full read is due.
- **Quick refresh** also says **No** from the second refresh in a row that could not tell what changed and went on with a full read by itself, for example because the list of the newest books, which it goes by, is gone or fails. A refresh that finds new books in that list could tell, also when it has to read everything for them. The next refresh that can tell takes this back, and so does a change of what the app goes by.
- **Series dates** and **Newest books** do not say **No** for good after the server broke its word once. The next full read that can judge it starts anew, and the row can say **Not checked yet** again until the server has shown it once more.
- If a catalog gets a list of the newest books, or gets it back, **Newest books** says **No** until the next full read that counts.
- After an update of the app, some rows can say **Not checked yet**, and **Last full read** can lack the number of series, although the source was read before. An earlier version did not note these things. The next full read that counts brings them, which can take up to a week. **Read Everything Again** brings them without that wait.
- After an edit of the source all rows start again.
- **Read Everything**, at the bottom, does the same as **Read Everything Again** in the source's menu, and the read goes on if you close **Info**. While the app reads the source, a stop button at the end of the row cancels the refresh, as **Cancel Refresh** does, and the line from the source's row in **Sources** stands below. The button is gone once you have tapped it, and VoiceOver says “Refresh cancelled”, while the line can stay for a moment until the read has ended. Without the button its place does nothing, so a second tap there does not start a read. During a refresh that reads less, you can still tap **Read Everything**, and a full read takes its place. It is dimmed while a full read is under way or asked for already; the stop button is not. At other times the time of the last good refresh stands there, as in the source's row, for example “Synced at 14:05 · Quick refresh”. If you cancelled the last refresh, or the server gave no answer when the app refreshed by itself or kept answering late, that stands behind the time where both fit on one line, and otherwise in its place. While something is wrong, as when a refresh failed or missed something, that stands in place of the time, and a later cancel above it. The result of a connection test stands only in the row, and before the first good refresh there is no time.

### When a removed book goes

A volume that you have downloaded, are downloading, have read in or have open stays in any case. For the others:

- **After full reads:** a book goes when two complete ones in a row did not find it. One is enough if the server had said at least an hour before that the book is gone, as below.
- **On a server whose dates or numbers of books are right,** it can go sooner, as long as the app goes by them (see [What a refresh reads](#what-a-refresh-reads)). When a refresh reads the series and the book is not in it, or when no list has the series any more, the app asks the server for the book's file, without loading it. If the server says that there is no such file (404 or 410), the app asks again in a later refresh, at least an hour on, and takes the book away if the answer is the same. After any other answer, or none, the book stays.
- **Where the app goes by the newest books, or by nothing,** it asks too, but only notes the answer, because the book can have moved to a series that this refresh did not read. The next complete full read that does not find the book then takes it away.
- **Some books always wait for two complete full reads:** those in no series, those that can only be read page by page, and those whose download the server redirects to another server or to an address that is not the book's. To have such a book gone now, choose **Read Everything Again**, and once more when that has ended.
- The app asks for no book if the refresh missed a list, and takes none away after an answer if an entry could not be read. The server also has to answer well for a book that it still lists; the app tries up to three. Otherwise it could be a server that has lost sight of all its files.
- If more than 50 books, or more than a tenth of the source, seem to be gone at once, the app asks for none of them, and the next refresh is a full read. It does this once, and again only after a full read has been complete.

### How far a refresh is

Each source that is being read has a line of its own. It changes at most twice a second.

| Line | When |
|---|---|
| “Stump: reading the catalog” | The app has not found a list of series yet, and has read fewer than ten lists. |
| “Stump: 340 series found” | It reads the pages of a list of series. |
| “Stump: 400 of 1,127 series” | It reads the series of that list, and has read 400 of them. When it reads only what changed, it counts only the series that it reads, such as “3 of 12 series”. |
| “Stump: 400 of 600 series in Manga” | The same in a catalog with several libraries. The app counts each library by itself. |
| “Stump: 340 lists read” | The app has read ten lists or more and found no list of series. Each page counts as a list. |
| “Stump: reading the last lists” | The series are read, and the app reads the lists that it left for the end. |
| “Stump: saving” | All lists are read. If saving is quick, this line may not show. |
| “Stump: checking for removed books, 3 requests done” | The app asks the server for books that this refresh missed (see [When a removed book goes](#when-a-removed-book-goes)). What the refresh found is in **Library** already. |
| “Home: reading the library” | Home is a Taiyaku source, which has no count. |

“, waiting for the server” stands behind the line of an OPDS source from a request that its own server did not answer until that server answers again.

After the last list of a full read the app makes a few requests to learn how the server tells of changes (see [Refreshing an OPDS source](#refreshing-an-opds-source)). The line then stays as it was, such as “Stump: 1,127 of 1,127 series”, until the app saves. Only a line that counts lists goes on counting, as does what iOS shows of a refresh in the background.

- **The button in the corner of Library** refreshes the library, group or source on screen. While any source is being read it shows a spinner instead, and a tap opens a list with the line of every such source and the time at which its read began, such as “Since 20:14”. The line of an OPDS source has a **Cancel** button (see [Refreshing an OPDS source](#refreshing-an-opds-source)). The list includes sources that are not on screen and those that the app reads by itself. The one that has run longest comes first. A source leaves the list when its read ends, and the list closes after the last one. For half a second after that a tap on the button does nothing, so that a tap meant for the list does not start a refresh. To refresh another library while a source is being read, pull down.
- **The spinner of a pull** closes in **Library** when the refresh ends, and after one second at most; a longer refresh goes on. On the page of a series, in the OPDS browser and in **Arrange Libraries** it closes when the page has loaded. On all four it also closes when the app leaves the screen.
- **A second pull** in the same library, group or source waits for the refresh of the first and starts no other. The exception is a pull on a single Taiyaku source or one of its libraries or groups: if the app was away since the first pull, you have edited the source, or **Arrange Libraries** has saved a change or shown one from another device, the app reads the source again. After an edit of an OPDS source, a pull on that source alone waits for the read that the edit began. After a cancel, a second pull that takes in the cancelled source also reads it again, beside a refresh that is still under way.

### What a notice says

The first line of a notice tells what happened, the second what the library has. The reason follows, such as “The request timed out.”

| What happened | Notice |
|---|---|
| Nothing came of a new source | **“Stump” could not be read**<br>Nothing was added. The app tries again by itself. |
| Only part came of a new source | **“Stump” is not complete yet**<br>1,114 of 1,127 series are here. The app tries again by itself. |
| The same, but no list failed, for example when an entry is malformed | **“Stump” was read only in part**<br>Only the reason follows. |
| Part of a new source is here, and the rest could not be saved or a later refresh failed | **“Stump” could not be refreshed**<br>The library shown is not complete yet. |
| A later refresh got only part | **“Stump” was refreshed only in part**<br>13 of 1,127 series could not be read and may be out of date. |
| A later refresh failed | **“Stump” could not be refreshed**<br>The library shown may be out of date. |

- A source counts as new until one refresh has read everything, even if some lists came late. Editing the source does not change that, except that it counts as new again when you turn **Browse Live** off.
- The count is that of the last refresh, so the library can have more series than it says. A series that is in two libraries counts twice. There is a count only if each list that failed was the first page of one series. A refresh that read only what changed gives none. Without a count, the notice of a new source says “Some series are missing.” if a list failed, and only the reason if none did. The notice of any other source says “The library shown may be out of date.” If lists failed and there is no count, the reason begins with their number, such as “13 lists could not be read.”
- If the server gives no answer when the app refreshes by itself, and the catalog cannot be read for that reason, a notice from before stays as it is. If there was none, one comes only if the last refresh that missed nothing is a day old or more, or if there has been none. In each case the source's row in **Sources** and its **Info** say “The last try got no answer.”
- After three full reads in a row that missed nothing, but read some lists only after the others, the source's row in **Sources** and its **Info** say: “The server answered some lists late each time, so books that it no longer has may still be shown.” **Library** shows no notice, because everything on the server is there. This goes with the next complete refresh, and also with any that misses something or cannot be saved.

## Sign-in details and linked files

The first time the app connects to a server on your own network, iOS asks whether it may. That first connection can fail even if you allow it; try again. If you chose not to allow it, turn **Taiyaku** on in the iOS Settings app under **Privacy & Security → Local Network**.

A source's password, API key and session cookies go only to that source's own server: the scheme, host and port of its address. Feeds and manifests can link anywhere.

- A link to another server, such as covers on a CDN, is fetched without them. If that server refuses, the message names it; a cover is simply missing, and a refresh treats the list as one that failed and reads the rest. Your own server counts as another one when it writes its links under a name that is not in the source's address: use the name from the message in the address.
- If the source's address is https, an `http://` link to the same host is fetched over https at the source's port.
- If the source's address is http, they also go to https on the same host, at the same port number or at 443. Any other port counts as another server, because one machine can run several services.
- A redirect to another server, or from https to http, drops them. A sign-in or download that fails for that reason asks you to check the source's address.
- When you change a source's server, user name or password, its running downloads stop before the change is saved. After a change of user name or password they start again with the new one; after a change of server they stay paused, and its waiting downloads are paused too. The refresh that follows gives each download whose book it finds the new address; for a source that is browsed live, opening or downloading the book from the server's lists does. Resume it after that; it starts over there. A refresh can also find a file at another path of the same server: a running download still finishes at the old path, and one that is paused starts over at the new path when you resume it.
- Cookies are kept in memory only, and dropped when you edit or delete the source. Standard downloads continue indefinitely in the background. Behind a gate that needs cookies, downloads run in the source's in-memory session so they can finish brief switches away from the app, pause with resume data if iOS reclaims background time, and automatically resume from where they left off when you return to the app.

Settings → About links to the app's privacy policy.

## What an EPUB can do

A book shows only what its own file holds. Its scripts do not run, and it loads nothing from the network: no images, styles, fonts, media, frames or connection hints. A chapter stays on screen until you leave it: it cannot load itself again or replace itself with another page, inside the book or outside it. A frame whose page is written in the chapter itself (`srcdoc`) stays blank. A link you tap still opens another chapter or your browser. Holding a link to the web does not load its page either: in a book of a Taiyaku server it opens a menu without a preview.

The text a book gives for readers without scripts (`<noscript>`) is shown. If a chapter hides all of its other text and shows no picture, as one that waits for a script does, the reader shows that text too. A chapter that shows anything keeps the rest hidden, as its style says. Text that a script would write is not shown.

## Prerequisites

- macOS with Xcode 27+ / iOS 27+ SDK (verified with Xcode 27.3). The app itself runs on iOS 17 and later.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- SVG renderer for the generated App Icon PNGs: either `web/` dependencies (`pnpm -C web install`, using `@resvg/resvg-js`) or `librsvg` (`brew install librsvg`)

## Unit Tests (SwiftPM)

All `TaiyakuKit` modules (`CoreModels`, `TaiyakuDesign`, `Storage`, `ArchiveReader`, `TaiyakuAPI`, `OPDSClient`, `DownloadEngine`, `ReaderEngine`, `AppUI`) run directly on macOS without booting an iOS Simulator:

```bash
swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit
```

`--no-parallel` runs one test at a time, as CI does. Without it, tests can fail on a busy Mac because their time limits run out while they wait their turn (docs/ci.md, "The workflows that are not jobs").

CI also fails when the coverage of these tests is under its floors (docs/ci.md, "The iOS gate"). To check that before a push, from the repository's root:

```bash
TAIYAKU_SKIP_LOOPBACK_TESTS=1 swift test --no-parallel --enable-code-coverage --package-path clients/ios/Packages/TaiyakuKit &&
  node scripts/coverage-floor.mjs "$(swift test --show-codecov-path --package-path clients/ios/Packages/TaiyakuKit)"
```

`TAIYAKU_SKIP_LOOPBACK_TESTS=1` leaves out the tests that CI cannot run, so that the figure is CI's.

`swift test` makes a macOS build, which leaves out the code inside `#if canImport(UIKit)` or `#if os(iOS)` and the tests of it. Before merging a change to such code or its tests, run the package's tests on an iPhone simulator, from the repository's root:

```bash
caffeinate -i scripts/ios-simulator-coverage.mjs
```

It prints how much of the iOS-only code the tests cover, in total, by module and by file, lowest first, with how many tests passed and how many were skipped. It fails when the total is under its floor (docs/ci.md, "The iOS gate"). No CI job runs it.

- **Node:** the version in `.node-version`. The command refuses one that is too old for it.
- **Simulator:** an iPhone 17 Pro, whose run the floor was set from; that run was on iOS 26.5. Another iPhone's name or UDID can follow the command, but its figure may differ. Of several simulators with one name it takes the one with the newest iOS. An iPad is refused.
- **Time:** more than an hour. Keep the Mac awake for the whole run, with its lid open: a test that is waiting when the Mac goes to sleep can fail. `caffeinate -i` stops idle sleep, not the sleep of a closed lid.
- **One run at a time in a worktree:** a second start is refused, exits with 2 and names the process it has to wait for. A run that was killed does not block the next one, but `kill -9` can leave its `xcodebuild` running: stop that before you start again.
- **Settings for the tests:** variables that start with `TEST_RUNNER_` do not reach them, because they change which tests run.
- **Log:** `clients/ios/Packages/TaiyakuKit/.build/ios-simulator-coverage/xcodebuild.log`, with the result bundle `tests.xcresult` beside it. The next run replaces both. The figures are only printed, so save the output if you want to compare a later run with it.
- **Space:** the build stays in that directory, about 1.7 GB in each worktree. You can remove the directory when no run is using it; the next run then builds everything again.
- **A failed test:** the command still prints the figure, says that it does not count, names the test and exits with 1. A figure that counts needs a whole run with no failure. It exits with 1 too when the total is under the floor or a source file with iOS-only code is missing from the report, and with 2 when nothing was measured.

While you work on one suite, run it alone from the package directory:

```bash
cd clients/ios/Packages/TaiyakuKit
xcodebuild test -scheme TaiyakuKit-Package \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -parallel-testing-enabled NO \
  -only-testing:AppUITests/ChipStripTests \
  CODE_SIGNING_ALLOWED=NO
```

A filter that matches no test still ends with `** TEST SUCCEEDED **`, so check that the log says `Test run with` and the number of tests. The suites of `ReaderOnScreenTests` stand inside a type of the same name, so one of them needs that name twice, as in `-only-testing:ReaderOnScreenTests/ReaderOnScreenTests/BookLastPageTests`.

`ReaderOnScreenTests` lays out the comic and book readers. `ReaderEngineTests/BookPlaceOnScreenTests` checks that a book keeps its place, and `ReaderEngineTests/BookChapterSwipeTests` that a swipe past the end of an EPUB chapter opens the next. After a change to a reader's layout, run all three on an iPad simulator too: the same `xcodebuild` command with `-only-testing:ReaderOnScreenTests`, `-only-testing:ReaderEngineTests/BookPlaceOnScreenTests`, `-only-testing:ReaderEngineTests/BookChapterSwipeTests` and `-destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)'`. A test's window is not the same on both: an iPhone gives it the screen's safe area wherever it stands and whatever its size, and a wide window there changes its size class after the first layout. The book reader also takes every window on an iPhone for a full screen, so without a camera cutout above it the text starts 16 points down, not 40 as in an iPad window smaller than its screen. A new test has to allow for that.

A test of a whole SwiftUI screen can work it through `HostedScreen` in `Tests/TestSupport`, which shows the screen in a window of its own, reads the labels that VoiceOver would read, presses buttons, types into fields and answers alerts. For such a screen it stands in for UIKit's presenting of sheets, covers and alerts, which does not finish in a test without an app; its comment lists what a test must not conclude from that.

When a change touches reading-progress sync, `ReaderProgressSession`, `ProgressStore`, or server `saves.rs`, run the checked-save probe suites locally in addition to `swift test` (which always runs `CheckedPositionSaveProbeTests`, and `ProgressServerStubContractTests` against every `"server"` verdict in `docs/contracts/position-saves.json`):

```bash
TAIYAKU_RUN_PROGRESS_PROBES=1 swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'ProgressFuzz|YSeqSuite'
```

That runs 600 comic seeds in `ProgressFuzz` (mixed clock skews) and 600 comic sequences in `YSeqSuite`. To cover book and spread modes or fixed clock skews, pass `FUZZ_BOOK=1`, `FUZZ_SKEW=0.0`, `FUZZ_RANGE=0-600`, `FUZZ_SEEDS=<n>`, `FUZZ_LOG=1`, `Y_KIND=comic|spread|book`, `Y_SKEW=0.0|60.0|-300.0`, `Y_RANGE=0-600`, `Y_SEQ="<total>:<tokens>"`, `Y_LOG=1`, or `TAIYAKU_PROBE_SUMMARY=1`:

```bash
TAIYAKU_RUN_PROGRESS_PROBES=1 FUZZ_BOOK=1 swift test --package-path clients/ios/Packages/TaiyakuKit --filter ProgressFuzz
TAIYAKU_RUN_PROGRESS_PROBES=1 Y_KIND=spread Y_SKEW=60.0 swift test --package-path clients/ios/Packages/TaiyakuKit --filter YSeqSuite
TAIYAKU_RUN_PROGRESS_PROBES=1 Y_KIND=book Y_SKEW=-300.0 swift test --package-path clients/ios/Packages/TaiyakuKit --filter YSeqSuite
```

When a local server is running, also run the live server loopback check:

```bash
TAIYAKU_LIVE_SERVER_URL=<url> TAIYAKU_LIVE_SERVER_KEY=<key> swift test --package-path clients/ios/Packages/TaiyakuKit --filter LiveServer
```

## Xcode Project Generation

`clients/ios/Taiyaku.xcodeproj` is generated from `clients/ios/project.yml` and gitignored:

```bash
xcodegen generate --spec clients/ios/project.yml
```

## Privacy Manifest

`App/PrivacyInfo.xcprivacy` tells Apple why the app uses certain system features, and that it neither tracks people nor collects data. Apple counts data as collected only when the developer or a partner can get at it; the app sends reading places and sign-in details only to the servers a person adds, and what the App Store tells it of the trial and the unlock to nobody. App Store Connect refuses an upload that uses one of these features without a reason. Apple lists [the calls that need one](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype) and [the reasons it accepts](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons).

| Feature | Reason | What the app does with it |
|---|---|---|
| File timestamps | `C617.1` | Reads the dates of its own cached files, to remove the oldest first, and calls `stat` to check whether a download is still there |
| System boot time | `35F9.1` | Times touches, page turns and short waits. Neither the boot time nor anything worked out from it may leave the device, except the time between two events in the app |
| User defaults | `CA92.1` | Keeps its own settings and records |

When a change uses a call from Apple's list in a new way, such as reading the free disk space or the dates of a file outside the app's own directories, add its reason to the file, to this table and to `AppPrivacyManifestTests` (in `Tests/AppUITests/AppAboutTests.swift`). GRDB and ZIPFoundation bring manifests of their own.

## Simulator Builds

After generating `clients/ios/Taiyaku.xcodeproj`, build for iPhone and iPad Simulators:

```bash
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build
```

List available simulator destinations on your machine with `xcrun simctl list devices available` if you want to substitute another iPhone or iPad model.

Xcode builds run `scripts/inject-build-info.sh` to embed the current git commit (or `TAIYAKU_COMMIT`, when set) into the built app's `Info.plist` for Settings → About without modifying tracked files. The script stops a build whose icons are not those of the app it builds, as after a try run that was killed, or whose icons have no record of a finished render. The error names the command that repairs it.

## Install your own build on an iPhone or iPad (Free Apple ID)

The app intentionally uses no paid-account entitlements (no iCloud Keychain sync, App Groups, or Push Notifications). Credentials are stored locally in the device Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and downloads use a standard background `URLSession`.

1. Generate and open the project in Xcode:
   ```bash
   xcodegen generate --spec clients/ios/project.yml
   open clients/ios/Taiyaku.xcodeproj
   ```
2. In Xcode, add your Apple ID under **Settings → Accounts** (a free Apple ID / Personal Team is sufficient).
3. Select the **Taiyaku** project → **Taiyaku** target → **Signing & Capabilities**:
   - Enable **Automatically manage signing**.
   - Select your **Personal Team** under **Team**.
   - Change **Bundle Identifier** from `app.taiyaku` to a unique reverse-DNS identifier you control (for example `com.yourname.taiyaku`).
4. Connect your iPhone or iPad via USB (or pair over Wi-Fi), enable **Developer Mode** on the device under **Settings → Privacy & Security → Developer Mode**, and select your device as the run destination.
5. Press **⌘R** (Run) to build and install. On first launch, trust your developer certificate on the device under **Settings → General → VPN & Device Management**.

Note: Apps signed with a free Personal Team expire after 7 days; reconnect and press **⌘R** in Xcode to re-sign without losing your local database, Keychain credentials, or downloaded volumes.

To try a branch without installing over the app you read with, see [Trying a branch on a device](#trying-a-branch-on-a-device).

## Trying a branch on a device

`scripts/try-app.mjs` installs the build of a worktree on your device as an app of its own, beside the app you read with. Such a try app has its own name (**Taiyaku Blue**, **Taiyaku Teal**) and takes that colour in its icons and accents; **Settings → About** says which name it was built under. That name, by default the branch's, is the *lane*. A lane gets the first free colour and keeps it until you release it or its worktree is gone.

It needs the [prerequisites](#prerequisites), Node (the version in `.node-version`), and the Apple ID, Developer Mode and trusted certificate of [Install your own build](#install-your-own-build-on-an-iphone-or-ipad-free-apple-id). Write its settings once, in `~/.config/taiyaku/try-app.json` (under `$XDG_CONFIG_HOME` if you set it):

```json
{
  "team": "TEAM123456",
  "device": "DEVICE-1",
  "bundleId": "com.example.taiyaku",
  "tryApps": 2
}
```

- `team` is your Team ID. Choose your team in Xcode, then run `grep DEVELOPMENT_TEAM clients/ios/Taiyaku.xcodeproj/project.pbxproj` before the project is generated again: that drops the team and bundle ID chosen there, and the script does it.
- `device` is the device's UDID, not its name: the **Identifier** that `xcrun devicectl list devices` or Xcode's Devices window shows. On recent devices it looks like `00008XXX-XXXXXXXXXXXXXXXX`. Older versions of `devicectl` show another identifier, `XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX`; take the UDID from Xcode then.
- `bundleId` is the regular app's bundle ID, the one you gave it in Xcode. A try app gets the colour added to it (`com.example.taiyaku.blue`). With another ID here, `--main` installs a second app instead of updating yours.
- `tryApps` is how many try apps there can be at once, up to 4. You can leave it out; it is then 2.

The script builds the worktree it lies in, so run that worktree's copy, from its root:

```sh
scripts/try-app.mjs                        # this worktree's build, as the branch's try app
scripts/try-app.mjs other-name             # under another name
scripts/try-app.mjs --fresh                # remove that try app and its data, then install
scripts/try-app.mjs --build-only           # build once and print the path; install nothing, but take a colour
scripts/try-app.mjs --status               # which lane has which colour
scripts/try-app.mjs --release              # give up the branch's colour
scripts/try-app.mjs other-name --release   # give up another lane's colour
scripts/try-app.mjs --main                 # origin's main, as the regular app
scripts/try-app.mjs --main --build-only    # build that; install nothing
```

- **Only a try app has Copy as Text**, at the bottom of the **Info** of an OPDS source. It copies the rows for a report about that server, with the versions of the app and of iOS, and leaves out the name and address of the source, your user name, and the names of libraries and series.
- **The regular app only gets main.** `--main` fetches and builds `origin`'s own `main` in a checkout of its own, whatever the worktree holds. A try run never installs or removes the regular app.
- **A try run builds the worktree as it is**, uncommitted changes included. An install reports uncommitted changes to tracked files, not new untracked files. While it runs, do not build in that worktree by hand: the icons there are in the try colour until it ends.
- **Release a lane when you are done with its branch.** `--release` frees the colour and removes the lane's build files. `--release NAME` also does this for a lane whose worktree is gone. The files are in `~/.cache/taiyaku-try-app` (under `$XDG_CACHE_HOME` if you set it). An app it installed stays on the device.
- **A colour keeps its data.** A try app keeps its sources, sign-ins and downloads from one lane to the next, until `--fresh`.
- **`--fresh` removes the try app from the device before it installs**, with its sources and downloads; you then add the sources and sign in again. The script asks for it, and installs nothing without it, when the app there has had database migrations that your build lacks. It compares their names only: if you edited a migration that the app has already run, use `--fresh` yourself, or the app keeps the old tables.
- **One run at a time installs on the device**, `--main` included; another says that it waits. Ctrl-C ends a run that waits or builds, but not an install that has begun: the run ends after it. An install that takes longer than ten minutes fails. After any failed install the app can be on the device all the same, without a record of it; run the same command again.

Limits:

- A free Apple ID allows three apps on a device: the regular one and two try apps. Any other app signed with that Apple ID counts too. To make room, delete one of those from the device, or a try app, whose sources and downloads go with it. When every colour is taken, the script names the lanes that hold them.
- With a home screen icon style that takes the colour out, such as **Tinted**, all these icons look the same, and only the name tells the apps apart.
- Profiles last 7 days, for try apps too, and each install prints the day its profile ends. Install again to renew one that has run out: a try run builds the worktree as it is then, `--main` the newest `main`. Xcode keeps a profile that is still valid, so an earlier run does not move the day.
- Reading progress syncs to the account a try app is signed in to, and so to the regular app on the same account. Sign in with a separate account to avoid that.
- `taiyaku://` links open the regular app only. In a try app, use its own QR scanner.
- The icon picker's descriptions still say vermilion in a try app.
- A branch without `scripts/try-app.mjs` needs `git rebase origin/main` first.
- Signing needs the Mac's screen unlocked. While it is locked, a build can fail with `No Accounts`, although Xcode has your account.
- An install needs the device connected or paired over Wi-Fi, unlocked and awake.

## Building for the App Store

Only the version for the App Store asks for the [trial and the unlock](#trial-and-unlock), and only the build setting `TAIYAKU_APP_STORE=YES` makes that version. Without it, or with any other value, the build succeeds too and locks nothing, so check the archive before every upload.

1. Generate the project and archive it, from the repository's root:
   ```bash
   xcodegen generate --spec clients/ios/project.yml
   xcodebuild archive -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku \
     -destination 'generic/platform=iOS' -archivePath <directory>/Taiyaku.xcarchive \
     -allowProvisioningUpdates CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=<Team ID> \
     TAIYAKU_APP_STORE=YES
   ```
2. Look for the mark in the archived app:
   ```bash
   plutil -extract TaiyakuAppStore raw <directory>/Taiyaku.xcarchive/Products/Applications/Taiyaku.app/Info.plist
   ```
   It has to print `true`. If it prints an error instead, do not upload that archive.
3. Upload the archive from Xcode's Organizer.
4. Install the build from TestFlight and check by hand what no test can. Purchases in TestFlight are tests and cost nothing; [Apple's page on the sandbox](https://developer.apple.com/documentation/storekit/testing-in-app-purchases-with-sandbox) says how to use test accounts there. Begin with an account that has neither the trial nor the unlock, and keep to this order: once the app has seen the unlock it stays unlocked, and a check that needs it locked would pass without testing anything.
   1. **A cancelled restore:** with the app locked, tap **Settings → Restore Purchases** and cancel the question for the password. No message appears, and the app stays locked.
   2. **A code:** make a sandbox offer code for the unlock in App Store Connect. Tap a locked book, choose **Redeem Code** on the screen that comes, and enter it. Apple's sheet stays until you close it, and then the book opens. Near the end of Settings is a section “Lifetime Pass”. Look also whether Apple's sheet shows the app's icon: for a copy that is not in the App Store it shows an empty frame there.
   3. **Without a connection:** close the app, turn on airplane mode and open it again. A downloaded or imported book opens.
   4. **Installing again:** delete the app and install it again under the same account. At its first launch, import a book and tap it at once. If the screen with the unlock comes at all, it goes by itself, and the book opens without **Restore Purchases**.
   5. **Another Apple Account:** delete the app, change to an account that has not bought the unlock, and install it again. Settings must begin with “Trial and Unlock” and have no “Lifetime Pass”. Then change to the account that has bought it and tap **Restore Purchases**. Now Settings has “Lifetime Pass”.

After the release, redeem one real code yourself before you give any out.

A try app never sells anything: a build with both `TAIYAKU_APP_STORE=YES` and `TAIYAKU_TRY_LANE` stops with an error, and `scripts/try-app.mjs` installs no app that has the mark.

## Timing page turns in the comic reader

An app launched with `TAIYAKU_PAINT_BENCH` in its environment turns and flips the pages of each comic you open by itself, and prints how long each press took to paint. Only Debug builds can do this. For times close to a Release build's, build Debug with optimisation, and give it a bundle identifier of its own so that it installs beside the app you use:

```bash
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath <build directory> -allowProvisioningUpdates \
  DEVELOPMENT_TEAM=<team> PRODUCT_BUNDLE_IDENTIFIER=<identifier> \
  SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule ENABLE_TESTABILITY=NO build
xcrun devicectl device install app --device <device> <build directory>/Build/Products/Debug-iphoneos/Taiyaku.app
xcrun devicectl device process launch --console --device <device> \
  --environment-variables '{"TAIYAKU_PAINT_BENCH":"1"}' <identifier>
```

Then open a volume and leave it open until the last line. A run takes about five minutes, or longer when pages load slowly. The volume needs:

- **Two comic editions.** Without a second one there is nothing to flip to or compare.
- **At least 85 pages** in the edition it opens in. A shorter volume is refused.
- **A wide screen**, so hold the device in landscape. Below `760 pt` Compare Editions is left out.

**The bench turns pages for real, so it saves reading progress**, on the server too. Use a copy of the volume, or an account whose place in it does not matter.

Each layout, Single Page and then Compare Editions, is timed in five rounds: one to warm up, then two without page matching and two with it, in turn. Each round with it starts with no page measured, whatever the app's own setting is. After Single Page's rounds come 20 cold first flips, without and with page matching in turn, each at a page that has just been drawn and not been measured.

Each press prints one line, between those that open and close the run:

```text
paint start {"run":1,"pages":237}
paint {"run":1,"layout":"single","round":3,"matching":"on","action":"first flip","page":40,"ms":84.6,"lead":7.9,"measured":true,"linedUp":true}
paint {"run":1,"layout":"single","round":3,"matching":"on","action":"page turn","page":41,"ms":16.9,"lead":9.2}
paint skipped {"run":1,"layout":"compare","reason":"the screen is too narrow"}
paint incomplete {"run":1}
```

- `run` counts the volumes opened since the app was launched. Volumes are told apart by it and by `pages`, the page count of the edition that was opened.
- `round` counts a layout's rounds from 1. The cold first flips are round 6.
- `matching` is `"off"` or `"on"`, or `"warm-up"` in a layout's first round, which has page matching on. That round finds pages not fetched yet, so leave it out when you compare the two.
- `page` is the index of the page shown after the press, counted from 0.
- `ms` runs from the press to the frame due to show the page. It is `null` when nothing was painted within 10 seconds.
- `lead` is how many milliseconds were left before that frame when the page was found ready. Near zero or below, the page may have missed that frame, and the real time may be longer than `ms`.
- `measured` and `linedUp` are on the lines of flips only: whether the two pages to line up were measured when the flip was pressed, and whether the page came lined up. Both are `false` without page matching, and for a flip back to the page that was read. A page can come lined up though the two were not measured: the flip waited for them, or used their files' usual correction.
- `paint skipped` says what was left out and why. When it is only the rest of the cold first flips, all of Single Page's rounds were run before that. Even in those, a flip that never painted leaves out the flips that would have followed it at that page. Closing the volume ends the run, and a reader that changes to another layout, as when the window gets too narrow for Compare Editions, ends that layout's part.
- The last line is `paint done` when every press was made and painted, and `paint incomplete` otherwise.

## Testing the /book reader with real touches

`clients/ios/TouchProbe` is an app that shows the `/book` reader alone, over a book it makes up, and a UI test that taps and swipes it. `ReaderOnScreenTests` calls the reader's own code. The probe's touches reach the reader through UIKit and WebKit, as a finger's do, so it also finds the faults that come from those two. No CI job runs it: when you change how the `/book` reader turns pages, or its links and menus, run it yourself, on an iPad simulator:

```bash
cd clients/ios/TouchProbe
xcodegen generate
xcodebuild test -project TouchProbe.xcodeproj -scheme TouchProbe \
  -destination 'platform=iOS Simulator,name=<an iPad simulator>' \
  -derivedDataPath <build directory>
```

- `testHorizontalBook` opens the book in English, whose pages go left to right. It takes about 32 minutes.
- `testVerticalBook` opens it in Japanese, set vertically: the next page is on the left, and a swipe to the right goes forward. It takes about 9 minutes.
- `testComparedBook` opens a short book in Compare editions, Japanese beside English, holds a word and chooses **Highlight match** in the menu, twice, taps at the page's edge and swipes in the highlight match mode that this starts, and then taps and holds there with the mode off. It takes about two and a half minutes.
- `testBookOfOnePage` pulls a book of a single page past both its ends. It takes under a minute.
- `testHeldLinks` holds words and a picture that lead to the web, a picture that is no link and one that leads into the book. Each has to open its menu, a picture's with **Save to Photos**, and none may ask the web server in the test for a page. Then a tap on the words, and **Open** in their menu, each have to hand the link on once. It takes about a minute.

Each test is a row of steps. All of them run, whatever the ones before them did, and each prints one line. In `testHeldLinks` a second one says what the web server was asked for, and what the menu offered or how often the link was handed on:

```text
STEP 2 swipes forward on a slant of 13 degrees: expected 2, got 2; reader at page 110, scroll view at page 110; 0.00 points off a page's place, 0.00 slid aside, 0 covers; 2 fingers down, 2 touches arrived, 0 double taps; lines 597 to 707 of probe-en.txt
```

- **Required steps** fail the test when the reader turned another number of pages, or when it came to rest more than half a point off a page's place. They also fail it when the scroll view stands at another page than the one the reader reports, when a cover is left over the page or a transform holds it aside, or when the reader asked for the next or the previous volume and should not have, or did not and should have. They are taps, swipes both ways, swipes each followed by a tap once the page is at rest, swipes that begin while a tap's page is still sliding, taps that slide 14 points, flicks of 25 points left, down and up, swipes on a slant of 13 and 24 degrees, `paced` taps in the text and in the outer margin, a swipe forward after four changes of the window's width, the second and the fourth of which have to bring the book back to its page, the device turned while a finger holds the page between two pages, and a slow pull and a short flick past the first and the last page, each of which has to ask for the volume there and come back to its page. In `testHorizontalBook` and `testComparedBook` four holds of 0.8 seconds on words at the page's edge have to turn no page. In `testComparedBook` the first two required steps hold a word, the second one that begins a sentence and a line: **Copy** and **Highlight match** both have to appear without the menu's arrow, and choosing **Highlight match** has to turn no page, light a sentence and start the mode. The second step's word is there on a 13-inch iPad's screen (1032 by 1376 points); on another the point can miss the text. The first hold after the simulator started has been seen to open no menu, so the test makes one before the steps, and its `HOLD` line says whether a menu opened. The three steps after those are in the mode: a tap on a sentence at the page's edge and one in the margin there, each of which has to turn no page and leave a pair lit, and a swipe forward, which has to turn the page and leave the pair lit. The mode has to stay on through all three. Then the test ends the mode, and the steps after that are taps on the right, eight of them and then six 250 ms apart, each of which has to turn a page, a tap on the right while a pair is lit by a jump, which has to turn the page and put the pair out, and a tap on the right while a word is selected, which has to turn no page, followed by one that has to turn it. The words that these steps hold and tap are likewise there on a 13-inch iPad's screen. The test fails once, at its end, and names each step that went wrong.
- **Printed steps** never fail the test for what the reader did: the `rapid` steps, whose fingers come down the moment the last one lifts and of which the simulator loses some that slide, the `paced` taps that slide 6 points, swipes each followed by a tap a tenth of a second after the lift, flicks of 25 points to the right, the slant of 37 degrees, the four taps after all that, a finger that holds the page between two pages while the window changes its width, a selection dragged to the page's edge, arrow keys and space, flicks of 60 points past an end of the book of one page, and a double tap on a word, sent to a point that has a word on a 13-inch iPad's screen (1032 by 1376 points) and can fall between two lines on another. The selection and the double tap also print whether **Copy** appears. The keys always reach the app, but WebKit does not always scroll for them: without a count of the moves it made, the line says nothing about them.
- `NOT SENT AS NAMED` fails the test for either kind of step: the simulator sent something else than the step's name says, so its result says nothing about the reader. A `paced` step gets it when a gap between two taps is more than 15% longer or shorter than its name's, and the swipes that begin during a slide get it when one came down before the first frame of its slide or after the last. Both get it when the number of fingers that came down is not the number the step sends. A step that changes the window's width under a finger gets it when the book was not laid out for a new width just once. The line gives the pace, or the times, that were measured, with a dash for a time that does not exist.
- `not laid out for another width` also fails the test for either kind of step. A step that begins after changes of the window's width is not run when the book was not laid out for one of them within half a minute, as when the app did not hear of the change. The step that turns the device has been run by the time the device is turned back, so when the book is not laid out for that, it gets a second `STEP` line.
- `expected` and `got` count pages, forward as positive. A step that changes the window's width under a finger has `expected to stay at page` instead, with the page the reader was at once the book was laid out for the new width.
- Steps that change the width, and `RESIZE` lines, say where the book stands and where it `was` before the change: the page, the `first block on the screen` and the `block the reader remembers`. A page lost to a change of width shows in the first two. It does not show in the third, which a layout leaves as it is. A dash stands for a first block that the web page did not name.
- `asked for the next volume` counts what the reader asked for at an end of the book. Behind it are how far past the end the finger let go and the velocity UIKit gave the reader, which it tells a flick by. The velocity's sign is that of the scroll view's offset.
- `the scroll view left a page's place` counts the moves that no finger made, which are WebKit's or come of a change of width. The reader puts them back.
- `RESIZE` lines, between the steps, say how long the book took to be laid out for a new width, and where it then stood. The number of pages changes with the width, so compare a page with one that has the same number of pages behind it. A line with `and back` does that for a window made narrower and then as wide as before: with the book at another page than before, the step after it fails.
- `fingers down` counts the fingers that came down on the page, and `touches arrived` the touches the app was given for them. When the second is lower, look first for an animation of the reader's that does not allow touches: UIKit gives the app none of the touches made during one.
- `PROBE_COMPARE=<edition>` in the app's environment opens the book compared with that edition, as `testComparedBook` does with `en`. The state that the app gives the test has `lit=1` while a sentence is lit and `lit=0` otherwise, and `mode=1` while the highlight match mode is on and `mode=0` otherwise.
- `double taps` counts how often a recogniser of WebKit's that wants two taps fired.
- `probe-en.txt`, `probe-ja.txt`, for the compared book `probe-ja-en-300.txt`, for the book of one page `probe-en-1.txt` and, for the book of links, `probe-en-4.txt` hold what the app saw: every touch, every frame in which the page was not at rest, and `STUCK` when that lasted a second after the last touch. They are in `Documents` under the directory that `xcrun simctl get_app_container <simulator> dev.taiyaku.probe.TouchProbe data` prints, and the next run writes over them.

To run some of the steps, put parts of their names in front of `xcodebuild`, as in `TEST_RUNNER_PROBE_ONLY='paced,swipes forward'`. A test with no such step is skipped. `TEST_RUNNER_PROBE_REQUIRED=1` leaves the printed steps out, with or without `TEST_RUNNER_PROBE_ONLY`. `TEST_RUNNER_PROBE_TRANSITION=instant` or `fade` changes how a tap turns the page; without it, pages slide. With either, the step whose swipes begin during a slide is left out, and its line says so. Any other value fails the test. With Reduce Motion on in the simulator no page slides whatever the transition, and that step is left out as well.

`XCUICoordinate.tap()` waits for the app to be idle before each tap, so it cannot keep a pace. The steps that need one send their touches together, as one event. The simulator plays the fingers of an event one after another and leaves out the time between them, so a pause is a finger on a spot of the app's that the reader is not told of. These steps use two event classes of XCUIAutomation's that Apple does not declare, `XCPointerEventPath` and `XCSynthesizedEventRecord`. If an Xcode release drops one of them, the test fails and names it.

## Trial and unlock

The version for the App Store opens books for free for 7 days and then needs one purchase, for life. A copy that you build from source and a [try app](#trying-a-branch-on-a-device) have neither: they open every book, show nothing of it and never call StoreKit.

In the App Store version:

- **Someone without sources reads of the trial and the price first**, on the empty Library and Sources screens. It is not there during the trial or once the unlock is owned, and comes back when the trial ends without a source.
- **Settings begins with the section “Trial and Unlock”.** Its first row says how the trial stands and what the unlock costs. The whole section has the same tint as the notice for someone without sources. Once the unlock is owned, the section is “Lifetime Pass”, and from the next visit to Settings on it stands above About.
- **Only opening a book is locked**, wherever the book is, downloads and local imports included. Browsing, sources, refreshes, downloads, marks and saved places work without the trial or the unlock. A book that is open when the trial ends stays open, and its reader still goes on to the next volume.
- **The trial** begins when someone starts it, not when the app is installed. It lasts 7 times 24 hours and belongs to the Apple Account, so a new install does not begin it again.
- **The app keeps the App Store's last answer** in `UserDefaults`, under `readingLock.purchases`, so reading works offline. An empty answer does not take the unlock away; only a refund, or Apple's revoking it, does.
- **Both are non-consumable products** in App Store Connect: `taiyaku.trial.7day`, which is free, and `taiyaku.unlock.lifetime`. If the App Store does not return the unlock, or the trial while it is still on offer, the screen says that the App Store can't be reached.

Limits:

- Setting the device's clock back lengthens a trial.
- A refunded free trial may be started again. A device that knows when the first one began goes on counting from then, but a new install may not.
- Once the app has seen the unlock it trusts it, with or without a connection, until Apple reports a refund or takes it back.
- After a change of Apple Account, the date on which an earlier account's trial began stays until the app is deleted and installed again.

[The guide](../../docs/guide/reading.md#the-trial-and-the-unlock-in-the-ios-app) says what a reader sees of it. To make this version, see [Building for the App Store](#building-for-the-app-store).

### Testing the purchases

`swift test` covers the rules and the screens with a stub in place of the App Store. The UI tests in `StoreTests` buy, refund and restore against StoreKit's own test server. They need an iPhone simulator, not a device, and [Node](#trying-a-branch-on-a-device), but no App Store Connect. No CI job runs them, so run them after a change to the purchases, to their section in Settings or to what the empty Library says of them:

```bash
cd clients/ios
xcodegen generate
xcrun simctl bootstatus '<an iPhone simulator>' -b
xcodebuild test -project Taiyaku.xcodeproj -scheme TaiyakuStore \
  -destination 'platform=iOS Simulator,name=<an iPhone simulator>' \
  TAIYAKU_APP_STORE=YES
```

- **With the setting** 14 tests run, on the App Store version. **Without it** the one other test runs, on any other copy, which must have no such section in Settings and say nothing of a trial in the empty Library. Run both.
- **Boot the simulator first**, as above. A run that has to start it can end with “Application failed preflight checks” before any test begins.

StoreKit on the simulator takes a test session only from an app that claims the entitlement `get-task-allow`, and wants it of the app and of the test runner. `project.yml` gives it to the app, in a debug build for the simulator with the setting and in no other. Xcode has no setting for the runner, which it copies ready made, so `scripts/allow-storekit-tests.mjs` adds a section with the claim to the build's copy and signs that again. Xcode's own file stays as it is. The script stops the build when it cannot do that:

- `the executable has no room for another section`: the runner of this version of Xcode leaves too little space for the section.
- `not a 64-bit Mach-O executable` or `the executable has no __TEXT segment`: the runner is no longer in the format that the script reads.

In each case the script needs a change for that version of Xcode. The app itself is not affected.

## Reading progress sync

When synced with a Taiyaku server that returns `save` ids on positions, every progress save carries a random `save` id and the server save ids the reader has already seen (`knew`):

- **Another device read on or finished:** If another device saved a place this reader has not seen — in this edition or as a newer position or finish in another edition of the same volume — the server refuses the write (`409`) and returns its current positions. An open reader shows `"Continue from page N"`, `"Continue from N%"`, `"Continue from page N (<edition>)"`, `"Continue from N% (<edition>)"` for cross-edition non-finish offers, or `"Finished on another device. Go to the last page"`. Accepting moves there (switching edition or comic/book reader mode for cross-edition and cross-media offers) without sending a `PUT`; dismissing, turning after the offer appears, or drifting onto the last page under the offer and closing or switching editions sends the local place carrying the offered id in `knew` (even on the last page).
- **Newly finished on another device:** Opening a volume whose server state was not yet known as finished on this device shows `"Finished on another device. Go to the last page"` without persisting the notice to `pending_position_offers`. Accepting, dismissing before moving or scrolling, or closing sends `0 PUTs` (keeping the finish on the server until you turn a page); turning after the offer appears starts a reread carrying the finish id in `knew`. Volumes already finished, marked read, or refreshed as finished on this device reopen silently.
- **Opening saves nothing:** A volume is saved from the reader's first turn, scroll, jump or change of edition on, not when it opens. A finished volume stays finished until then, and a new one is not in Continue Reading yet. The exception is a comic or a `/book` book that is all on one page: opening it finishes it. A `/book` book that opens on its last page is finished by reading on there, though no page follows.
- **Offline turns and relaunches:** Save ids, `knew` maps, waiting conflict offers, and comic edition layouts persist in the local store. A conflict that arrives in the background or closes unseen stays on disk and is offered the next time the volume opens in that edition and media kind, even offline after a relaunch. Downloaded comics opened offline capture member-page anchors (`at`) from their stored edition layouts so queued turns land on the right page even if chapters are renumbered on the server, falling back cleanly if the anchor is later gone.
- **Finishes, clears, and removed works:** Reaching the last page outside an active offer or choosing **Mark as read** omits `knew` on its first send; if a send fails after it may have reached the server, retries carry the turn's `knew`. When a volume is marked unread on the web, a waiting turn with no reader open on that edition and media kind is dropped instead of restoring the old place, while an open reader resends with an empty `knew`. Permanently missing (`404`) or emptied works clear their pending sync flag while keeping local progress.
- **Source changes and older servers:** Deleting a Taiyaku source (including pruned or download-backed volumes) clears all stored reading progress, known save ids, waiting offers, edition layouts, unshown flags, and pending library marks while bumping the source's session epoch so in-flight responses are dropped; changing a source's address, kind, or sign-in clears checked-save state and pending library marks, resets any queued turns' `knew` maps to `{}` with fresh save ids, and increments the session epoch. Older Taiyaku servers whose positions omit `save` ids continue using timestamp comparison without sending `knew`.

## Reading Direction

Comic reading direction resolves without waiting on the network (three levels for Taiyaku and local imports; four levels for OPDS sources with discovered libraries):

1. **Series or standalone title override** (set from the Series Detail toolbar or the comic reader HUD; choosing *Automatic* removes the override, while an explicit choice stays pinned across volumes and editions even when equal to the current default).
2. **Library agreement** across all visible libraries containing the series, regardless of where the volume was opened (libraries set to *Use global* or *Use source* are ignored; if two libraries disagree, resolution falls back to the OPDS source default when set, otherwise the account or device global default).
3. **OPDS source default** (OPDS sources only, when configured under *On This Device*).
4. **Account or device global default** (new installations default to right-to-left).

Reading direction controls apply to comics only (navigation, spreads, and the filmstrip); EPUB books hide the control, and Taiyaku sidecar edition alignment and server progress slots continue to use `work.reading`. Changing layout mode or instant page turns inside the reader never overwrites reading direction defaults.

- **Taiyaku account sync:** Settings → Reading Direction lists each Taiyaku server by source name with its global default and per-library choices. Edits persist locally first and sync per verified server account via `/api/me/reading-direction`. Background refreshes take effect on the next reader open or volume handoff and never flip pages mid-session.
- **Offline and older servers:** Edits made offline queue durably and reconcile on reconnect or source refresh. Downloads store their direction identity and library memberships for offline resolution; legacy downloads without recoverable identity remain *This session only* until the catalog identifies them. Older Taiyaku servers without `/api/me/reading-direction` stay usable in local-only mode (indicated in Settings → Reading Direction) and are rechecked on source refresh.
- **Editing a Taiyaku source:** After a change of address, choices that were not sent yet are dropped, because the new address can be another server. After a change of user name or password they are sent once the server confirms the same account. Choices made in local-only mode, and those made before the server had answered to the sign-in that is being replaced, are dropped. For a source without a sign-in, a new name drops these too.
- **OPDS and local imports:** Non-Taiyaku sources live under *On This Device* in Settings → Reading Direction, share the device default, and never send reading-direction network requests. OPDS sources with 2 or more discovered libraries (or a single library that already has a saved library override) show a drill-down row (summarizing the effective default or library override count) leading to the source default picker (*Use global (RTL/LTR)*) and one picker per OPDS library (*Use source (RTL/LTR)*). Resolution follows four levels: series/title override → OPDS library agreement → source default → device default. Single-library OPDS sources without a saved library override and local imports keep a flat inline picker row. Downloaded OPDS volumes refresh their stored library memberships after each catalog refresh so offline resolution stays aligned once libraries are discovered.
- **When an OPDS catalog changes:** The choice for a series, or for a book in no series, stays with it through every refresh, complete or not, and when you change the source's address after its server has moved (see [Refreshing an OPDS source](#refreshing-an-opds-source)). A series, or a book in no series, that shows up as new there starts without a choice (a new book in a series that already has a choice follows the series). When you change a source's server, the app waits until a refresh recognises a book of the library there or a complete refresh finishes; until then, a series on the new server with the same title or identifier as one you have shows the old choice, while a choice you make for a new series or title is kept. If that first complete refresh recognises none of the library's books, the app takes the new address for another server and drops the stored choices for series it lists that the library already had, so a series there starts without a choice even if it shares a title or identifier with one of yours; changing the address back does not bring those dropped choices back (choices for series the other server did not list stay). That same unrecognized complete refresh also drops all stored library choices from before the move (even when the new server uses matching library keys), except choices still referenced by orphaned downloads. A book that comes into a series follows the choice for that series, and its own is dropped. When a refresh removes the last volume of a series, the choice for it goes as well. In a source that you [browse live](#browsing-an-opds-source-live), the choice for a series that leaves **Library** goes as well (unless still referenced by an orphaned download). When a complete refresh removes an OPDS library with no kept volumes, its library choice is deleted as well (unless still referenced by an orphaned download). The library choices of a source that you [browse live](#browsing-an-opds-source-live) are kept but not shown, and only an orphaned download still opens in them. Once it is a copy again, the first complete refresh that finds a series deletes those of libraries the server no longer has (unless still referenced by an orphaned download). If the source's server changed meanwhile and that refresh recognises none of the books from before the change, all of them go, as above, even if the server is the same and only lacks those books. If no such book is left, nothing can show that it is another server, so the choice for a library with a matching key stays. The choice for the source stays until you delete the source.

## Compare editions (Manga)

You can choose **Compare Editions** as the global default under **Settings → Reader Defaults → Page Layout** (always available). In the reader layout menu, **Compare Editions** appears only on volumes with two or more comic editions:

- **Wide screens and fallback:** Side-by-side comparison activates at `760 pt` or wider (iPad or landscape). On narrower viewports or single-edition volumes, the reader falls back to single-page mode without overwriting your saved **Compare Editions** preference.
- **RTL and LTR ordering:** The active edition sits on the reading-leading side—right in RTL, left in LTR—with the companion edition opposite it. Subtle side-aligned edition labels appear beneath the top bar only while the HUD is visible. Only the active edition saves reading progress, handles checked-save conflicts, and drives end-of-volume navigation.
- **Gaps and unaligned pages:** Each active page maps to its aligned counterpart in the companion edition. Missing counterpart pages and unaligned editions show a placeholder message beside the active page.
- **Selecting and swapping editions:** When comparing, the edition pill shows `Active ⇄ Companion` and offers **Swap Editions** (moving to the aligned page and transferring progress ownership to the newly active edition), **Active Edition**, and—on volumes with three or more comic editions—**Companion Edition**.
- **Offline alignment caching:** Fetched `TaiyakuWorkDetail` sidecar JSON (including alignments) and each volume's chosen companion edition key persist locally so compare mode stays aligned offline after a relaunch. Editing a Taiyaku source's address or sign-in details, or deleting the source, clears its cached work detail JSON and companion choices.

## Lining up two editions

Two editions of a volume are rarely scanned and cropped alike, so the same art comes out at another size and place in each. The comic reader measures each pair of pages, and draws the other edition's page at the size and place of the page you are reading, which is itself always drawn as it is:

- **Where:** In **Single Page**, the page you switch editions to is lined up with the one you were reading, until you turn the page. In **Compare Editions**, the companion is lined up with the active page. **2-Page Spread** and **Vertical Scroll** are drawn as they are.
- **Measured ahead of time:** A moment after you stop at a page, the app measures it, the two after it and the one before it. For that it fetches small copies of the other edition's pages from the server while you read, or reads them from a downloaded edition. What it measures stays on the device, for the 32 pairs of files used last and up to 400 pages of each, and those line up offline too.
- **Pages it has no measurement for:** Switching editions waits up to half a second for one, and not at all when you turn or switch quickly. Compare Editions never waits. A page not measured yet, nearly blank, or too unlike its counterpart gets the usual correction for that pair of files, or is drawn as it is when there is none yet. In Compare Editions it can also be drawn as it is when it loads before the page beside it. A page on screen never moves: a measurement that comes in late is used the next time the page appears.
- **Pages left as they are:** Wide pages, joined spreads, and pages with no counterpart in the other edition.
- **What it needs:** A Taiyaku server that has the two editions aligned. Local imports and OPDS volumes are drawn as they are.
- **Turning it off:** **Settings → Reader Defaults → Page Matching**. It is on by default. While it is off, nothing is measured or fetched for it.

## EPUB books (/book engine)

For Taiyaku sources that serve `/api/works/{work}/book`, EPUB volumes open in the structured `/book`-first reader instead of unpacking the raw `.epub` archive:

- **Single edition, Compare editions, and Interlinear:** Volumes with two or more selectable EPUB editions offer **Compare editions** (side-by-side aligned columns at `760 pt` or wider, falling back cleanly on narrower viewports) and **Interlinear** (aligned translations displayed beneath each sentence). In Compare editions, hold a word and choose **Highlight match** to light its sentence and the match in the other edition. This also starts the highlight match mode, in which one tap on any sentence, also at the page's edge, lights it and its match in place of the last pair. A sentence without a match is lit alone. A tap between two lines or two sentences counts for a sentence beside it, but one on the blank rest of a paragraph's last line is off the text. In the mode no tap turns a page, and pages turn by swipe. A tap off the text opens the menu in the middle of the page, and anywhere in scroll layout, and does nothing at the edge of a paged book. While the menu is open and no text is selected, any tap that is not on a link or a picture closes it and lights nothing. A pill at the bottom of the page, **Highlight match** with an ✕, shows that the mode is on. On an iPhone and in a narrow iPad window a highlighter symbol stands for the words. The pill stands in the line of chapter and progress, between the two, and a long chapter title is shortened to make room for it. It gives way to the menu, the search panel, the text settings and the end-of-volume banner, and takes the place of the search stepper. The mode lasts through page turns, jumps and a swap of the editions. The light lasts through page turns and jumps: the pair is still lit after a turn, a jump from the contents, the chapter buttons, the slider or the way back after a jump. It goes out on a swap of the editions, and when the page loads anew, as for a change between pages and scrolling or a way back that leads into the other edition. The next tap on a sentence then lights a pair again. The ✕ ends the mode and puts the light out, and so do leaving Compare editions and opening a search result. A link followed to another place in the book lights the sentence it lands on, in place of any lit pair, and starts no mode. With the mode off, a tap in the middle of the page puts that light out, and so does one at its edge, which in paged layout also turns the page. A tap on text or margin while text is selected only drops the selection, also in the mode, with the menu open or closed. Holding text for half a second or longer selects it and turns no page, and a link to another place in the book is not followed. **Hide translation** masks each interlinear translation until tapped to reveal it.
- **Where a book opens:** A book with no place saved opens at its beginning, at the cover if it has one before its text. Otherwise it opens at your place. That is always a place in the text, so if you turn back to the cover and close the book there, it opens at the first text the next time.
- **Picking a companion:** With two or more selectable editions, the editions menu lists **Companion Edition**. A pick made while reading one edition opens the paired view used last (**Compare** or **Interlinear**), or **Compare** if there was none.
- **The edition pill:** In **Compare**, the menu shows a small pill that names each column's edition, the active one on the left. Below 760 pt the editions are stacked, the active one first, and the pill names them in that order. Each name is a menu, and the button between them swaps the two. So does choosing the companion as the active edition, also in a book with three or more editions. Side by side, the columns change places at once and you stay on the same page; stacked, the text at the top of the page stays on it. For a moment you see a picture of the page, and it cannot be turned or scrolled until the page itself is ready, which takes longer in a long book. Making any other edition the active one loads the book anew: the page you were on stays in view and fades, after a moment in a long book, until the new one opens at the matching sentence. If you go back before you have moved, you return to the page you left, or in a scrolling book to the line you left or at most a paragraph above it. The pill stands centred in the row of the top buttons. Long names are shortened to fit there, and where even that leaves too little room, as on an iPhone in portrait, the pill moves to a row of its own just below, where the names have the width of the screen to share.
- **Search in a book:** The menu's magnifying glass opens the search, beside the page on an iPad and as a sheet on an iPhone or in a narrow iPad window. The menu goes away when you start to type, so that more of the page shows. Beside the page, the status bar goes with it. The menu goes away at once when the search opens with your last search still in it. With the search beside the page, tap the middle of the page to bring the menu back, in the highlight match mode a spot there off the text; the search stays open until you close it. If the field is empty, the search closes with the menu. After you choose a result, **Back to where you were** above the results returns you to the page you were on before the first one. It hides when you scroll the results down and comes back when you scroll up. It applies to EPUB files too.
- **Saving a picture:** Hold a picture and choose **Save to Photos** to put it in your photo library. The first time, iOS asks for permission. If you chose not to allow it, the menu still offers it but nothing is saved: choose **Add Photos Only** for **Taiyaku** in the iOS Settings app under **Privacy & Security → Photos**.
- **Show Chapter and Progress:** This switch in **Aa** keeps the chapter title and your progress on the page while the menu is closed. It is on by default. The line stays where it is when the menu opens around it, and only its colour changes. In the highlight match mode, a chapter title that was shortened for the mode's pill also gets its full length back. Turned off, the text runs further down the screen, and the line comes and goes with the menu. It applies to EPUB files too.
- **Exact block progress sync:** Progress saves carry the active block index (`slot`) directly with `at: null` and, on completion, an `epub` end observation carrying the edition's `progress_revision`. Cross-edition server position offers translate block indices through the alignment map while `/book` is loaded.
- **Two-tier caching and offline pinning:** Opening a book serves cached `/book` JSON immediately and revalidates its `ETag` in the background. Completing an EPUB download pins `/book` JSON and that edition's referenced inline and figure images under the downloads directory (`BookPinned`) so the book stays readable offline; offline mode restricts edition switching and multi-edition modes to editions downloaded locally. **Clear Cache** removes only streamed book data (`BookCache`) and keeps pinned downloads intact. Changing a source's address or sign-in details, or deleting the source, purges both tiers.
- **Download-only, older server, and archive fallback:** Download-only accounts (`403`) and older servers without `/book` (`404`) skip `/book` pinning cleanly when downloads finish and open through the local `EPUBArchive` reader with a notice explaining why book alignment is unavailable. Unpinned offline downloads, OPDS books, and local EPUB imports also stay on the `EPUBArchive` reader.

## UI & Liquid Glass Design Conventions

All new iOS/iPadOS screens (including the upcoming EPUB reader) must carry forward Taiyaku's iOS 26 Liquid Glass design system via the shared `TaiyakuDesign` module:

- **Use `TaiyakuDesign` primitives:** Import `TaiyakuDesign` for Paper/Ink/Vermilion-Coral tokens (`TaiyakuPalette`, `TaiyakuTheme`), concentric float geometry (`TaiyakuChromeMetrics`), and glass modifiers (`TaiyakuGlassGroup`, `.taiyakuGlassSurface`, `.taiyakuEmbeddedControlPill`, `.taiyakuCoverBadge`, `.taiyakuGlassButtonStyle`). Do not duplicate palette or glass helpers inside feature modules.
- **Floating HUDs over media:** Use `.taiyakuGlassSurface(in: ..., role: .mediaOverlay())` (`Glass.clear` + Ink tint) over manga/book pages and live camera feeds so chrome stays genuinely translucent while keeping contrast over bright pages. Align floating bottom chrome to `TaiyakuChromeMetrics` (`14pt` horizontal, `12pt` regular / `20pt` compact bottom, `24pt` continuous corner radius).
- **Floating app chrome & navigation:** Group adjacent floating glass controls inside `TaiyakuGlassGroup`, use `.taiyakuGlassSurface(in: ..., role: .regularChrome, interactive: true)` for floating filter/section chips, `.taiyakuGlassButtonStyle(prominent:)` for standalone/floating CTAs, and keep root navigation on iOS 18+ `TabView` + `.tabViewStyle(.sidebarAdaptable)` (with iOS 17 fallback).
- **Cover placeholders:** Show the title and, at 64 pt wide or more, the item's author when artwork is missing. Individual volume covers in Series Detail and Downloads show only the volume's own author; an authorless volume shows its title only. The Series Detail header can use the first authored volume when the series has no author.
- **Never nest glass-on-glass & keep scrolling grids fast:**
  - On glass over an ebook page, a tap that is on no control must do nothing: neither turn the page nor press a control nearby. Put `.keepsTaps(in:)` on the glass and `.takesTaps()`, before any `.disabled`, on every control in it. A control without `.takesTaps()` gets no taps at all.
  - Controls embedded inside a glass HUD must use `.taiyakuEmbeddedControlPill(active:)` (smoked translucent Ink pill, never nested `.glassEffect` or vanishing low-opacity white fills).
  - Repeating cover badges inside `LazyVGrid` / scrolling collections must use `.taiyakuCoverBadge(in:)` (lightweight smoked Ink pill with light foreground) rather than per-cell live `.glassEffect` lenses, keeping adaptive sidebar/grid animations smooth on all devices.
  - Repeat rows in a `LazyVGrid`, `LazyVStack` or `LazyHStack` with `ForEach(mainActor:)`, never the plain `ForEach`: SwiftUI can make them off the main thread, and Swift then ends the app (O995).
  - Never draw custom capsule backgrounds inside iOS 26 toolbar items or place glass pills inside grouped `List`/`Form` rows; let native `Form`, `List(.insetGrouped)`, and `.presentationDetents` inherit system Liquid Glass automatically.
- **Availability & macOS test compatibility:** Deployment target is iOS 17.0. Gate iOS 26 APIs behind `#available(iOS 26.0, *)` (always pairing `.ultraThinMaterial` + Ink scrim on iOS 17–18 media fallbacks, never unblurred low-opacity fills), iOS 18 `Tab`/`.sidebarAdaptable` behind `#available(iOS 18.0, *)`, and UIKit-backed views behind `#if canImport(UIKit)` so `swift test` runs cleanly on macOS.
- **Zero binary images in git:** Keep app icons and vector art as text SVG sources rendered during `xcodegen`.
