# iOS: show an OPDS library while it is still being read

2026-12-22. Approved by Davey the same day. Written against main at `9944336c4`. File names are under `clients/ios/Packages/TaiyakuKit/Sources`.

## Intent and why

A refresh of an OPDS source shows nothing until the whole catalog is read. On 2026-12-22 Davey added a Stump source on their iPad and pulled to refresh. After more than four minutes the library was still empty. Then the screen went off and iOS suspended the app. After a wake the app saved 1,114 of about 1,127 series, did not say that some were missing, and queued the whole source to be read again. Later came a warning: "The request timed out."

## Goals

1. The first read of a source shows series as they are read, saved in small batches. Books are still removed only after two complete refreshes miss them.
2. Progress is shown, such as "Stump: 400 of 1,127 series".
3. The screen stays on during a refresh the person started.
4. An interrupted refresh goes on from where it was.
5. One slow request neither ends a refresh nor raises a warning.
6. A notice matches what the person has.
7. A new source is read at once, on every path that adds one, and the app shows that it is being read.

## Non-goals

- Reading while iOS has the app suspended.
- Making Stump's lists faster. Why they are slow is not known; PR 1 logs how long each list takes.
- Taiyaku sources, except for goal 7.
- A cancel button. Only editing or deleting the source cancels its refresh, as today.

## How it works today

- **Reading.** `OPDSAdapter.crawl` fetches the first page of every list on a level, six at a time, and records none until all have arrived. `normalize` groups the books at the very end.
- **Saving.** `AppRouter.crawlAndStoreCatalog` then calls `addCrawled`, joins duplicates, moves downloads, counts missing volumes and, after a complete crawl, calls `finishCompleteCrawl`.
- **Slow answers.** `fetchFeed` allows 12 seconds. It asks again after `networkConnectionLost` or a `Retry-After`, never after a timeout. If the first list fails, so does the refresh.
- **Suspension.** The crawl goes on after the wake, but lists that were in flight count as failed. The app saves what it has, says nothing, and `interruptedOPDSRefreshes` has the whole source read again.
- **Adding a source.** `SourceEditorSheet.save` starts the first refresh. The row in Sources shows a spinner only for its own button, and the empty Library says "Pull down to refresh" even while a refresh runs.

## Approaches

**A. Save finished series during the first read, then save the whole as now (recommended).** A series appears once, with its books. The final save is today's, so the end result is too. Later refreshes show changes only at the end.

**B. Save every list as it arrives, on every refresh.** This shows things soonest. But preview groups such as "Latest Books" bring one book of a series long before its own list is read, so series would appear half-filled, and moved books could lose their reading place.

**C. Show all titles first and fill them in.** The grid would settle soonest. But a series takes its ID from its books when they name one (`OPDSAdapter.seriesID`), so a title could turn out to be another entry. It also needs a stored "not read yet" state and reading on tap.

## The design

### Starting the first read (goal 7)

Two add sheets exist, the one in Sources and the one a connect link opens. Both use `save()`, which returns before the refresh if its task was cancelled or the sheet has gone. For a new OPDS source nothing waits before that check, so a miss is unlikely. A Taiyaku source that first fetches a key can miss its refresh if the sheet goes at the wrong moment.

- A new `AppEnvironment` method saves the source and starts its refresh in a task of its own. The sheet only closes.
- A stored marker, `unfinishedFirstReads` in `UserDefaults`, is set when a source is added, and when a refresh starts with nothing stored. The first read that ends in a full save clears it, as does deleting the source.
- If the app is closed right after saving, the next launch reads the source, as today. But a return within 60 seconds of another refresh skips it. Sources with the marker no longer wait.
- The row in Sources and the empty Library take their state from the environment, so every refresh shows there.

### Requests that get no answer (goal 5)

An answer is believed, even an error such as 401 or 500. Only no answer (`OPDSCrawlGaps.isLostConnection`) from the source's own server gets another try. Linked servers keep their single try, and the `Retry-After` rules stay.

| Request | Tries | Time limit | Wait between |
|---|---|---|---|
| One that others depend on: the first list, the list of libraries, the next page of a list | 3 | 12, 30, 30 s | 2, 5 s |
| Any other list, such as one series | 2 | 12, 30 s | 1 s |

A server that is down from the start is reported after about 80 seconds if it is silent, and 7 if it refuses connections. `maxUnansweredInARow` stays 12 and counts lists, not tries. After six in a row the next lists get one try. A list keeps the number of tries that it was given when the crawl came to it, so a server that goes silent midway, with many lists left, is given up on after about 86 seconds, against 24 today. The last request under way ends after about 98 seconds. The refresh then waits 15 seconds and tries one list again (see the last section), so it ends after about 125 seconds.

### Going on after an interruption (goal 4)

- `CrawlState` keeps the lists that got no answer, each with its place, series name and library. It reads them again after the main lists, and once more at the very end. Rounds repeat while one brings in a list. If the app had given up on the server, it tries one list first. Only what is still missing counts as failed.
- No new try starts in the background. The adapter waits on a closure that returns once the app is in front, so a locked screen uses up no tries.
- `handleForegroundActivation` joins an activation already under way before `isInForeground` is set. A crawl inside it would wait forever, so the flag has to be set first.
- The silent partial save and the full second read go away. `interruptedOPDSRefreshes` stays only for a save that failed after the app left the screen.

If iOS closes the app, the crawl in memory is lost. Saved batches stay, and the next launch reads from the start. PR 4 could keep each answer on disk until its refresh ends, and reuse answers less than an hour old. On 2026-12-22 the app was suspended, not closed, so PR 1 covers what happened.

### Keeping the screen on (goal 3)

One object, `ScreenAwake`, is the only code that sets `isIdleTimerDisabled`; nothing sets it today. It holds a set of reasons, so a later use, such as the reader, adds its own.

The refresh reason is worked out, never switched: the app is in front, and a source in `opdsRefreshesAskedFor` has an entry in `activeOPDSRefreshes`. Finish, failure, edit, deletion and background each change one of these, so every path releases the screen. Pulling to refresh, the refresh buttons, and adding or editing a source count. An automatic refresh does not, until the person asks for one too.

### Progress (goal 2)

| Moment | Text |
|---|---|
| Before a list of series is found | Stump: reading the catalog |
| While the pages of that list are read | Stump: 340 series found |
| One library, or none | Stump: 400 of 1,127 series |
| Several libraries | Stump: 400 of 600 series in Manga |
| Lists set aside | Stump: reading the last lists |
| A catalog without a list of series | Stump: 340 lists read |
| A try got no answer | Stump: waiting for the server |
| Final save | Stump: saving |

The crawl reads one library to its end before the next, so the overall total is unknown until the last. The count is therefore per library.

Library shows one card above the notices, with a line for each OPDS source in view that is on its first read or was asked for. Sources shows the line for every refresh.

The text changes at most twice a second and lives in an object that only the line reads, so a new count does not redraw the grid. VoiceOver reads each line as one element that updates often, and announces the end of a read, not each count.

### Notices (goal 6)

| What happened | Title | Text, then the reason |
|---|---|---|
| First read, nothing came | "Stump" could not be read | Nothing was added. The app tries again by itself. |
| First read, part came | "Stump" is not complete yet | 1,114 of 1,127 series are here. The app tries again by itself. |
| Later refresh, part came | "Stump" was refreshed only in part | 13 of 1,127 series could not be read and may be out of date. |
| Later refresh, nothing came | As today | As today |
| The same, but automatic and without an answer | None while the last good refresh is under a day old | Sources says: The last try got no answer. |

An automatic try without an answer leaves the last problem in `OPDSRefreshRecord` as it was, so "not complete yet" does not turn into "failed". New fields in that record must be optional. Otherwise stored records no longer decode, and the app forgets which volumes were missed.

### Batches (goal 1)

**What is ready.** A series is ready when its own list, opened from a list that names it, has been read to the last page, with the lists below it, and nothing failed. All its books must get one ID from `seriesID`. Each series is handed over once. These wait for the final save:

- books in no series, because a later list can still name one, as BookLore's do;
- books known only from a preview group or a flat list of books;
- a list whose books belong to several series;
- a second list for a series already shown, such as one of the same name in another library;
- everything in the lists set aside.

**Reading in order.** `crawl` records a list as soon as all before it have arrived. Three rules keep the result as it is today:

1. Reserve every list of a level before opening any below it. Otherwise a link inside one series could read a later one under the wrong name. Undo reservations that a limit cuts off, or `reachedLimit` goes unreported.
2. Record in list order, because `merge` keeps the first name it sees.
3. Keep to six requests at once. A next page uses the free slot; before lists below are opened, those in flight finish.

**Which refreshes.** Only a first read, as the marker says. `movedVolumes` compares the whole crawl with the whole library; seen from one batch, every stored book outside it looks missing. If a batch saved a moved book as new, `MovedVolumes` would join the two later only on the source's own server. On a linked one the book would stay there twice, with the reading place on the old entry.

A first read also saves only at the end when a server move is pending, when the source has another former address, or once a second try finds a book on a server that no stored book is on.

**Saving.** The adapter hands each batch to an async closure. A new `CatalogStore` method shares the steps of `addCrawled`, skips `movedVolumes`, and only adds and updates. `noteAddress` runs before the first batch, so that a later change of address still finds these books. A batch that cannot be saved ends the batches, not the read, and the final save reports the fault. At the end the whole crawl is saved as today, joins and downloads included.

**What can still change at the end.** A series can gain a library, or books from a second list. A book moves if only a later list names its series; after a partial read it stays, as the README says.

**The two-miss rule.** Batches never call `noteMissing` or `finishCompleteCrawl`, the only steps that decide and remove. Both run once, after the whole crawl. `collected` never loses a book, so every batch's books are in the final save and none counts as missed. A read that is cut off reaches neither step.

**Cost.** `reloadFromStore` reads every series again on the main thread, and `DatabaseQueue` lets one user in at a time. Neither has been timed on an iPad with 26,784 volumes and a 47 MB database. So:

- The first batch goes one second after the first series is ready. Later ones go five seconds after the last was shown, or ten times as long as the last reload took, if that is more.
- Writes keep today's steps of about 200 volumes.
- Batches reload with `preservingLibraryMembership: true`, or an open search goes blank each time.
- While a book is open, batches are saved but not shown.

New series go straight to their place in the chosen order. `scrollPosition(id:)` should keep the tile in view from moving. Whether it does in this nested grid is unconfirmed, so it is tried on a device first.

## What the person sees

First read, before and after the first batch:

```text
Library                      (spinner)
| Stump: 340 series found            |

         Reading "Stump"
  Series appear here as they are read.

Library                      (spinner)
| Stump: 400 of 1,127 series         |

All Series                  388 series
[cover] [cover] [cover] [cover]
```

A later refresh that the person asked for:

```text
Library                      (spinner)
| Komga: 1,800 of 2,242 series       |
| Stump: waiting for the server      |

All Series                3,369 series
[the library as it was]
```

The row in Sources, right after adding:

```text
Stump                        (spinner)
Stump: reading the catalog
```

## Edge cases

| Case | What the person sees | Next refresh |
|---|---|---|
| Source edited | The batches stay; the save starts a new read | A new address turns batches off, a new password does not |
| Source deleted | All of it goes; a late batch writes nothing | None |
| One series keeps failing | "Not complete yet", with the count | By itself, half an hour later at most, once the app is opened |
| App suspended | The count goes on after the wake | None needed |
| App closed by iOS | The saved series, usable | At the next launch, from the start, with batches |

## Tests

| Test | Defect it catches |
|---|---|
| A series is in the library while the last list is held back | Batches that come only at the end |
| A preview group, and a series of two pages | Half-filled series |
| Komga, Stump, Kavita and BookLore fixtures give the same rows with and without batches | Changed names or libraries |
| Twenty series, the first linking to the last | A series read under a link's name |
| Long series and lists below them | More than six requests at once |
| `maxFeeds` cut in the middle of a level | A lost `reachedLimit` |
| A later refresh with a book moved on a linked server | A doubled book, a lost place |
| Address changed after two batches | `noteAddress` called too late |
| Read cut off, then the server drops a saved series | Removal after one complete refresh |
| Source deleted between batches | Rows, address or marker left behind |
| First list times out once | A warning for one slow request |
| Two series lost in the background | A silent partial save, a second full read |
| Return while the first activation still runs | A crawl that waits forever |
| Automatic try without an answer after a partial read | "Failed" in place of "not complete yet" |
| An old stored record decodes | Forgotten misses |
| Screen reason after finish, failure, edit, deletion, background, and with two sources | A screen that stays on |
| Sheet closed during the save; return within 60 seconds | A source added but never read |
| Empty Library and Sources row during a first read | "Pull down to refresh" while reading |

`testCrawlAsksAgainWhenAConnectionIsLost` and "A failure after the app returned is told" count tries, so they change on purpose. "A refresh that the app left behind says nothing and is done again on return" gets a new meaning, and the tests that quote the notices get the new texts.

## Docs to update

- `clients/ios/README.md`, "Refreshing an OPDS source". New: batches, progress, screen, second tries, going on after a suspension, automatic first read. Changed: the rule on notices. All other rules hold, removal and moves among them.
- `docs/status.md`: one open item, closed by PR 3. `docs/notes.md`: times on the iPad before and after.
- The comment on `CrawlPauses.maxInAll`, which says that a crawl stores at its end.
- This document moves to `docs/superpowers/specs/`.

## How to split it into PRs

The order follows how much each PR improves what Davey saw, with one exception: PR 3 gains more than PR 2, but needs it.

1. **The read starts, survives and is visible** (goals 3, 4, 5, 7). It should prevent the stop, the silent gap, the second read and the warning. Goal 7 fits here: Sources and the empty Library say "Reading", without counts yet.
2. **The app says what is true** (goals 2, 6). It answers "is it stuck?". It lands before batches, so that a half-read library does not look like a whole one.
3. **Series appear as they are read** (goal 1). This ends the empty screen. It is the largest change and builds on both. Reading order and saving are separate commits.
4. **Going on after iOS closes the app**, not planned for now.

## Overlap with library-groups-ios

So far the branch has its plan and, uncommitted, the first models and API calls, in files this design leaves alone. The plan names these shared places for later:

- `AppRouter.swift`: `reloadFromStore`, `storeSource`, `deleteSource`, `fetchAndStoreCatalog` (it changes the Taiyaku branch, this the OPDS one), and the switches over `LibraryScope` in `refresh(scope:)` and `refreshNotices(for:)`. It adds a scope for groups, which the progress card must cover.
- `LibraryView.swift`: the scroll view. `CatalogStore.swift`: `recalculateSeriesCounts`, which every batch calls.

It takes migration v20; this design needs none. Whichever lands second rebases.

## Calls made

1. Books in no series appear at the end. So does everything from a catalog without a list of series.
2. An automatic refresh that gets no answer says so only in Sources, until the library is a day old.
3. The screen stays on for OPDS refreshes only, also while you use other parts of the app.
4. A first read counts as done at its first full save, even if lists are missing. Those appear at the end of the next refresh.

## Decided by Davey

1. **Should later refreshes show new series early too?** No. It risks reading places, and the library is already on screen.
2. **Should a read go on after iOS closes the app?** Not yet. It would keep thousands of answers on disk, and it has not been seen to happen. Decide after PR 3.
3. **Should the screen go off after some time, even if the refresh still runs?** No limit. A refresh ends by itself, but a very large catalog could keep the screen on for a long time on battery.

## Changed while PR 1 was built

- **Lists read out of turn.** A refresh that read a list only after others that come behind it adds and updates, but moves and removes nothing, and gives no notice if nothing is missing. In another order a book can get another series, and a refresh wrongly taken for complete could delete libraries and reading directions. The next automatic one waits as long as after a complete refresh, because otherwise a server that is late every time would be read in full every half hour.
- **Which next pages are read again.** Those of the first list and of the list of libraries are not, because all else depends on what they link to. Any other is, unless a page before it has a group, or has links in a list that is not one of series, because such a page, read by itself, could be judged differently.
- **The last round.** The one at the very end is left out if no list was asked for since the round before it, because nothing then tells that the server is back.
- **When another round follows.** Only after one that read at least half of the lists that it asked for, or when the crawl has asked for other lists since. That a round brought in a list is not enough, because a server that gives few lists would then get many requests for each one that it gives.
- **Before a server that gave nothing is asked again.** A round first waits 15 seconds, once for all servers, if the last thing that the crawl heard from one of them was a failure. A device that wakes up can need that long to find its network, and until then every request fails at once. The server need not have been given up on: with fewer than twelve lists left it is not, and the crawl would lose all of them, and with them the lists set aside. A refresh that hears nothing after such a failure takes 15 seconds longer for each round.
- **An absence during that wait.** The wait begins again after the return, because the device can lose its network in an absence.
- **Six in a row.** Besides a list without an answer, one that got 401, 429, 502, 503 or 504 counts, as it does for the twelve after which a server is given up on. One rule then tells of a server that is not serving.
- **The check for flat libraries.** When a round has read a list late, the crawl checks once more whether the libraries list only books, and then reads the lists of all series too. The first library with flat books can be one that was read only then.
- **A linked server that is gone.** One that cannot be found or connected to counts as failed at once, also when the app left during that try, because linked servers keep their single try. A request to one that timed out or lost its connection while the app was away is sent again.
- **A return during a refresh.** It sends waiting reading progress, and refreshes the Taiyaku sources if the app has left since that refresh began and the minute is over. A refresh can now last through a night, and what it did for the other sources is from before that.
- **A source that is being read.** An automatic refresh leaves it out. Whoever pulls to refresh meanwhile joins that refresh, and would wait for this source before the others are read.
- **A first read that failed.** A return that joins an activation still under way does not repeat the failed first read of an OPDS source. The next return after that activation does. The person was told of the failure, and can refresh by hand until then.
- **An activation whose app has left again.** If the app leaves before the refresh of an activation begins, that refresh is skipped, and the next return begins one. Otherwise it would note the time from before the absence.
- **The time of a refresh that lasted through an absence.** The app notes its last return as the start. What was read after a long absence would otherwise be due again at once.
- **A save that failed.** The next return does it again, without a notice, only if the app was away when the save began or left during it. Any other failure is told, because otherwise nobody would hear of a full disk, and each return would read the whole catalog again.
- **A lost connection that is told later.** When a Taiyaku source loses its connection in an absence during its first read, there is no alert at first, because the return can read it again. The app keeps the message, and drops it when a read of the source goes well, or when the source is edited or deleted. It shows the message once, as soon as the read of the return has failed, or the return does not read the source. Otherwise a wrong address of a new source would be told nowhere. While a sheet or the reader is open, or another alert is up, it waits until that has gone, because in a sheet the person can be correcting the address. If the read of the return ends first and goes well, it takes the marker away, and there is no message to keep.
