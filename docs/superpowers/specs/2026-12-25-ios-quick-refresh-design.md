# iOS: refresh an OPDS source by reading only what changed

2026-12-25. Approved by Davey the same day. For O1003. Written against main at `39c4eb1f`, and builds on `2026-12-24-ios-cancel-source-refresh-design.md` (O1004), which has to merge first. File names are under `clients/ios/Packages/TaiyakuKit/Sources`.

## Intent and why

Every refresh of an OPDS source reads the whole catalog again: 1,300 to 3,500 lists, minutes at a time, though a week often changes two series. It also shares its connections with the pages a person is reading. A refresh should cost about what has changed, start with what the person is looking at, and never slow reading down. It has to do so on servers we have and on servers we cannot test, and say openly what it can do with each.

## Goals

1. Page streaming and downloads come before a refresh.
2. The library on screen is refreshed first, then the rest of its source.
3. A source whose server tells what changed is refreshed by reading only that. A new book is not missed because the app trusted a signal that the server does not keep.
4. A server that tells nothing still works: slower, never wrong.
5. The person can see what the app found out about each source.

## Non-goals

- Browsing a source live with no copy of it. Davey wants this as an override for each source; it is the follow-up at the end.
- Reading in the background (O1005).
- Taiyaku sources, except that their pages and downloads also come before an OPDS refresh.
- Conditional requests. Of eleven servers read in source only one can answer a list with 304, and only when set to.
- Asking a server's own API, or knowing servers by name. What the app does follows from what a source has shown.

## What was measured and read

- **A Komga over 1.2**, 2,341 series: listing them took 23 s, all their books 192 s. 168 series got books later than their first ones, and none has a date older than its newest book.
- **A Stump over 1.2**, 1,127 series: 15 s and 191 s. 1,113 series are dated 1970. Of 18 that seem to have got books later, 16 are among them. Its list of latest books does not name their series.
- **Over 2.0** neither server gives a series a date.
- **Other servers, from their source:** only Codex 1.2 has real series dates. Kavita, COPS, Grimmory and BookOrbit send the time of the request. calibre, COPS, Codex and BookOrbit give each series a book count over 1.2. Most have a list of newest books; some leave out books or show only unread ones.
- **Other clients:** most browse live. None that was found yields to reading. Those that remove books do so only after complete reads.

## How it works today

- `OPDSAdapter` reads the root, then the libraries in a fixed order, six requests at once (`maxCrawlConcurrency`). Every request passes `CrawlTraffic.admitRequest`.
- The crawl takes its `URLSession` from `AuthenticatedSessionPool.shared`, as pages and covers do.
- A refresh from one library reads the whole source.
- An automatic refresh waits 4 seconds for each list the last one read: about 90 minutes for that Stump, 4 hours for that Komga.
- A book is removed after two complete reads in a row miss it (`OPDSRefreshRecord.noteMissing`).
- The date of a series in a list is read and dropped (`OPDS1Parser`), and `OPDSLink` has no field for it.

## Approaches

- **A. Keep the full copy, refresh it by the best signal the source has proven. Chosen,** with C as its last step. Library, search and offline use stay as they are. The most work, but it splits into small PRs.
- **B. Browse every source live and store only what is opened.** What most clients do, and the simplest. It gives up the whole Library and its search.
- **C. Rotation only: read a few series at a time.** Works on any server that can be read at all, but a new book can take a day or more to show.

## The design

### 1. Reading comes first

**Not built, by Davey's decision of 2026-12-26.** Measured first, a refresh made a page load 17.8% longer, within the 20% set below, and the reader's loading ahead hid it at a turn every ten seconds. The measurement is in the plan `2026-12-25-ios-reading-comes-first.md`. Come back to it if reading is slow during a refresh; a smaller form would read one list at a time while a reader is open or a download runs.

- The crawl gets a session pool of its own. Its cookies are then its own too, so a server may see one more sign-in.
- **While a page or a book being opened is loading,** no new crawl request starts. Requests under way finish. The crawl goes on one second after the last of them, or after 30 seconds if one hangs.
- **While a reader is open or a download runs,** the crawl has one request at a time instead of six. A long queue of downloads slows a refresh, but does not hold it back for hours.
- This goes for media from any source, because the slow part can be the person's own connection. Covers do not hold the crawl back.
- Pages that the reader loads ahead count as well, because the next page turn waits for them. They end soon after each turn, so the crawl goes on between turns.
- Waiting uses up no tries and no time limits, and is not counted as the app having left.
- After 5 seconds of waiting the progress line ends with ", waiting while you read".
- **Done when** a page over a slow connection loads within 20% of its time without a refresh. Measure before and after, with the connection limited to 5 Mbit/s and 100 ms. And a refresh still gets on while someone turns a page every ten seconds.

### 2. The library on screen first

- The crawl asks which library is on screen each time it is about to begin one, so a change of library during a refresh counts from the next library on. If none of the source's libraries is on screen, the order is today's.
- **On screen is the library that is chosen in Library,** also while a book or another tab is open. With all libraries, the whole source or a search of all libraries, the order is today's.
- This goes for every refresh of the source, also the first read, whose series then appear there first. So that a library which is still to be read can be chosen then, the first batch saves the names of all libraries of the source. One that is not read yet is empty until its turn.
- The final result does not depend on the order: names are settled in today's order when all is read. During a first read a book in two libraries can therefore stand under one series and move to the other at the final save.
- A library that is read earlier for this does not count as read out of turn, which would keep a complete read from removing anything.
- The root and the list of libraries are read first in any case, because only they hold the libraries' addresses.

### 3. Signals and how they are proven

For each series the app stores the **entry** that the source's list had for it: address, title, date as text, book count, and when its books were last read.

**One rule carries the rest: a changed entry always has its series read. Only skipping an unchanged one needs proof.** A wrong date then costs time, never a book.

| Signal | Proven when | Lost when |
|---|---|---|
| Book count | A full read finds that the count of every series that has one equals its books, and at least 9 in 10 series have one | A later read finds one that does not |
| Series date | 3 series got new books since they were last read, and each of their dates moved | One got a new book and its date did not move |
| Newest books | 3 new books came since the last full read, and the list had them all before the first page with only known books | It lacked one |

- **Proofs add up** over any number of reads, quick ones and the rotation included, and start again from zero when the signal is lost. Otherwise a quiet library would never prove anything.
- **Only new books are evidence for a date.** Many servers may not move it when a book is removed or renamed. Where it does not, the full read finds those changes.
- **Series without a count,** up to 1 in 10, are read each time where counts are the proven signal.

- A list of series is asked for a second time at least 2 seconds later, once in each full read. If dates differ, they are the time of the request, and are left out of the entry.
- A lost signal can be proven again from the next full read on. So a server update that breaks its dates is noticed, and so is one that mends them.
- The newest books are found by the rel `http://opds-spec.org/sort/new` or by the names and addresses that `CatalogList` knows. The app reads to the end of each page and stops after the first page with only known books, or after 10 pages, which counts as "too much is new".
- An edit of the source's address or a move of its server clears what was proven.

### 4. What a refresh reads

**A refresh that is not a full one** reads the root, the libraries and their lists of series, and then the books of every series that is new or whose entry changed. What more it reads depends on the best proven signal:

| Proven | Read besides |
|---|---|
| Series date | Nothing |
| Book count | Nothing. A book swapped for another waits for the full read |
| Newest books, naming their series | Those series |
| Newest books, without series | Nothing if none is new, otherwise a full read |
| Nothing, automatic refresh | The tenth of all series, at least 50, whose books were read longest ago |
| Nothing, refresh the person asked for | A full read |

- **Not every book comes from a list of series.** Up to 20 other lists of books, such as one of single volumes, are read each time. A source with more, or with none of its books in series, gets no quick refresh by date or count. Its newest books can still show that nothing is new. Otherwise it has full reads at today's pace.
- **A full read** is today's. It runs on the first read, once a week, and when the person chooses **Read Everything Again** in the source's menu. Until it has had two full reads, a source has only full reads, at today's pace.
- **A full read counts for all this** when it came to the end of the catalog, even if a list failed or an entry could not be read. A series whose list failed is stored as still to be read, and proves nothing. Otherwise one bad entry that never goes away would keep a source from ever having a quick refresh. What counts as complete for removing books stays as strict as today.
- **A full read asked for during a quick one or a rotation** stops that one and begins at once. It shows as one read with one Cancel, and is not a cancel by the person, so there is no day's wait.
- **A book that seems to be gone is asked for directly.** It seems gone when its series was read to the end without it, or when its series is no longer in a list of series that was read to the end, and no list read in the same refresh has it. No full read is needed for this:
  1. The app asks for the book's own file address, for the headers only (`HEAD`, or a `GET` that is ended after the headers where the server refuses that). For a series that is gone it asks for the series' address first, and for its books only if that is gone too.
  2. 404 or 410 means gone. The app asks again in a later refresh, at least an hour on, and removes the book if the answer is the same. A drive that was not mounted for a moment therefore costs nothing.
  3. A good answer means that the book is still there and has moved, or is hidden for now. It stays where it is, and the next full read settles its place.
  4. Any other answer, or none, proves nothing, and the book stays.
- **Guards.** In the same refresh a book that is still listed has to give a good answer, because a server can answer 404 to every such request. If more than 50 books or a tenth of the source seem gone at once, nothing is asked for and a full read is due.
- **A full read removes as today,** after two in a row that miss a book. What today's rules keep stays: books that are downloaded, begun or open.
- **An entry is stored together with the books read for it,** in one transaction. A refresh that fails, is cancelled or is cut off therefore never leaves a series looking up to date that was not read.
- A quick refresh is not a partial one: it raises no "refreshed only in part" unless a list that it asked for failed.
- The wait after a quick refresh is 4 seconds for each list it read, and at least 15 minutes.
- A source whose crawl ends at one of the adapter's limits gets no quick refresh, and its row says that the catalog is too large to read in full.

### 5. What the person sees

**Info**, in the source's menu in Sources:

```
Stump                                 Info
------------------------------------------
OPDS version         1.2
Last full read       24 Dec, 1,127 series

REFRESHING
Quick refresh        Some
  Can tell when nothing is new. New
  books mean reading everything.
Series dates         No
  They don't change when books are added.
Newest books         Yes
  Doesn't say which series a book is in.
Book counts          No

READING
Page streaming       Yes
Page counts          Yes

BROWSING
Series lists         Yes
Search               Yes

Copy as Text
```

- Each row is one capability with a state (Yes, No, Some, Not checked yet) and, where it helps, a line on what it means. Rows come from a list, so that a new signal adds one entry and no new view.
- **Quick refresh** is Yes when a date, a count, or a list of newest books that names its series is proven; Some when only newest books without series are; and No when nothing is, and the app goes through the series a few at a time.
- **The refresh and the screen read the same stored facts.** The screen can never say Yes while the app reads everything.
- "Not checked yet" is never shown as No. For a date that is not proven the line is "Checking whether this server reports changes."
- **Copy as Text** leaves out the address, the user name, and the names of libraries and series, so that it can go into a report about a server we do not have.

The row in Sources adds "Quick refresh" to its time of the last sync when that sync was one by a proven signal, and "Checked some series" when it was the rotation.

## PRs, in order

1. Reading comes first (part 1). Not built, see there.
2. The library on screen first (part 2).
3. Entries, signals and quick refresh (parts 3 and 4). Closes O1003.
4. The Info screen (part 5).

Each gets a plan of its own. 2 and 3 change `crawlAndStoreCatalog` or what it calls. PR 2 is O1010 and PR 4 is O1011.

## Tests

Each is watched failing with its defect put in by hand. The made-up server of `OPDSRefreshTests` gets one variant for each way servers behave, not one for each product:

- dates that move; that never move; that are the time of the request; that are the same for all series
- right and wrong book counts
- newest books that name their series; that do not; that leave some out
- none of these
- dates that move three times and then stop: the next full read finds the book and drops the signal

And: a quick refresh cut off between two series leaves the second due; a page that loads holds back the next crawl request, and one that hangs does so for 30 seconds only; a change of library during a read changes what comes next, and not the result; a removed book goes after two answers of 404 and stays after one; it stays when the server has it, gives another error, or answers 404 to a listed book as well; and a book that moved to another changed series is not asked for.

By hand: the Komga and the Stump above, each before and after a new book.

## Docs in the same PRs

`clients/ios/README.md` ("Refreshing an OPDS source", "How far a refresh is"), `docs/status.md`, and the measurements above in `docs/notes.md` with PR 3.

## Follow-up: browsing live only

An override for each source, wanted by Davey, with a spec of its own after PR 4. Settled so far: the person chooses it, also for a source that could be read in full; the catalog browser becomes the source's page and gets search; and a book that is opened is stored, so that Continue Reading and its place work. The app also offers it where a catalog is too large to read in full. What becomes of the copy that a source already has is for that spec.

## Left to the builder

Names, where entries and proofs are stored, how the crawl learns of loading media, and how the crawl is told which series to skip. New fields in `OPDSRefreshRecord` have to be optional.
