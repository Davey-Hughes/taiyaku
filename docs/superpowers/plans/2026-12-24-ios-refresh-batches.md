# iOS: series appear while a new OPDS source is read: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In the first read of an OPDS source, finished series come into Library in batches while the rest is still being read, and the library at the end is the same as without batches.

**Architecture:** `OPDSAdapter.crawl` records each list of a level as soon as all before it are in, and hands each finished series to a closure. A new `FirstReadBatches` in AppUI gathers them, saves them through a new `CatalogStore` method that only adds and updates, and reloads Library at a bounded pace. The save at the end stays as it is.

**Tech stack:** Swift 6, SwiftUI, GRDB, Swift Testing and XCTest, SwiftPM package `clients/ios/Packages/TaiyakuKit` (iOS 17, macOS 14 for tests). Paths below are relative to that package unless they start with `clients/` or `docs/`.

**Spec:** `docs/superpowers/specs/2026-12-22-ios-progressive-refresh-design.md`, "Batches (goal 1)". This is its PR 3. It closes O967.

## Global constraints

- Batches come only in a first read, as `unfinishedFirstReads` says when the crawl begins. A later refresh does exactly what it does today.
- Batches never call `noteMissing`, `finishCompleteCrawl`, `movedVolumes` or `join`. These run once, after the whole crawl.
- The final save gets the whole crawl, as today. After a complete read the stored rows are the same with and without batches.
- At most six requests at once. The tries, time limits and `Retry-After` rules do not change, and a catalog costs no more requests than before.
- No migration. New code for the batches goes in files of its own; changes in `AppRouter.swift`, `LibraryView.swift` and `CatalogStore.swift` stay small, because `library-groups-ios` works in them too.
- UI text and docs say "directory", never "folder". Comments say why, never what the code used to do (`scripts/check-comments.mjs`).
- Tests run one at a time: `swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`. The whole package, a simulator and the gate need a slot from the PR coordinator, which the controller asks for; single suites do not.
- Before a new test is trusted, the defect it names is applied by hand and the test is seen to fail. The report names each defect and the failure.
- Subagents delete nothing, push nothing and install nothing on a device.

## Review focus

1. A series whose second page fails: it is not handed over, and comes with the final save or stays missing with the notice of today. (Task 3)
2. The source is deleted or edited while a batch is being written: no row, address or marker is left behind. (Task 5)
3. The person reads or downloads a book of a batch before the read ends: place and download are still there after the final save. (Task 5)
4. The app is closed after some batches and opened again: the source is read again with batches, no book doubles, and nothing is removed after one complete refresh. (Task 5)
5. Library is scrolled down, or shows one library or a search, when a batch comes: covers in view stay put, new series of that library show once Library is back at its top, and results do not go blank. (Task 6)

---

### Task 1: Try whether the covers stay put

A try, not a change: nothing of it is committed. Needs a simulator slot. If there is none, Tasks 2 to 5 go first; only Task 6 needs the result.

**Files:** `Sources/AppUI/LibraryView.swift` (`libraryScrollView`, `seriesGridSection`), only in the working tree.

- [ ] **Step 1:** Put `.scrollTargetLayout()` on the `LazyVGrid` of `seriesGridSection` and `.scrollPosition(id:)` on the `ScrollView` of `libraryScrollView`. Add a debug timer that inserts 20 made-up series, spread over the sort order, every five seconds into a library of 300.
- [ ] **Step 2:** On the simulators refresh-tryout-iphone and refresh-tryout-ipad, look at: scrolled to the middle and still; during a slow drag; at the very top; with Continue Reading and a notice above the grid; after a pull (`returnsToTopAfterPull` must still work).
- [ ] **Step 3:** Report for each case whether the cover in view moved, with screenshots before and after an insertion. If it moved, try one alternative: the binding set only while the grid is scrolled away from the top.
- [ ] **Step 4:** Save the diff beside the report and take the change out of the working tree again with an edit. `git status` is clean.

**Ruling for Task 6:** if the covers stay put, Task 6 uses what worked. If they jump, new series are held back while Library is scrolled down, and shown at the top or when the read ends.

### Task 2: Read a level in order, without waiting for all of it

**Files:**
- Modify: `Sources/OPDSClient/OPDSAdapter.swift` (`crawl`, `reserveNextChild`, `crawlNextPages`, `CrawlState`)
- Test: `Tests/OPDSClientTests/OPDSClientTests.swift`

**Interfaces:** no public change. `buildLibraryIndex` returns the same index for the same answers.

Decisions:

1. `crawl` first reserves every child in order: `noteVisited`, and for one visited before the library membership as in `reserveNextChild` today. Only then does it ask for the first.
2. Children are asked for in list order, while results are recorded in list order: child `i` is recorded as soon as it and all before it have a result. Whether a server is given up on or at its limit is decided when the child is asked for, as today.
3. A next page of child `i` is asked for while at most five siblings are in flight. Before the lists below child `i` are opened, the siblings in flight finish, and no new one is asked for until the crawl is back on this level. Their results are kept.
4. Children keep their claim on `maxFeeds` before next pages and lists below: such a request is made only if the limit still leaves room for every sibling reserved and not yet asked for. Children that the limit cuts off are taken out of `visitedURLs` and `visitedBasePaths` again, unless they were there before, and go into `beyondLimit`.

- [ ] **Step 1: Write the failing tests** with the feeds helper `crawl(_:maxFeeds:...)` of the suite
  - `testSeriesIsRecordedWhileALaterListIsHeldBack`: a list of three series, the third held back; the second page of the first is asked for before the third is let go.
  - `testNextPagesAndListsBelowKeepToSixRequests`: twenty series, each with three pages, every fourth with two lists below it. The highest number of requests under way is 6.
  - `testSeriesLinkedFromAnEarlierOneKeepsItsName`: twenty series, the first links to the twentieth under the name "Next". The books of the twentieth are in the series with its own title.
  - `testLimitInsideALevelIsReported`: `maxFeeds` ends in the middle of a level, once with and once without next pages. `gaps.reachedLimit` is true, the requests number exactly `maxFeeds`, and no next page is read in place of a sibling.
  - `testOrderOfAnswersDoesNotChangeTheIndex`: the Komga and Stump catalogs of the suite, answered in reverse order within each group of six, give the same series, volumes and `seriesLibraryIDs` as answered in order.
- [ ] **Step 2: Run** `--filter OPDSClientTests`. The first test fails; the others guard rules that hold today, so prove each by its defect in Step 4.
- [ ] **Step 3: Implement** the four decisions.
- [ ] **Step 4: Run** `--filter OPDSClientTests` and `--filter OPDSTimeoutTests`; all pass. Apply by hand: children reserved only when asked for; seven requests; cut-off children left in `visitedURLs`; results recorded as they arrive.
- [ ] **Step 5: Commit** "Record each OPDS list as soon as those before it are in".

### Task 3: The crawl hands over each finished series

**Files:**
- Create: `Sources/OPDSClient/OPDSFinishedSeries.swift`
- Modify: `Sources/OPDSClient/OPDSAdapter.swift` (`buildLibraryIndex`, `crawl`, `CrawlState`)
- Test: `Tests/OPDSClientTests/OPDSClientTests.swift`

**Interfaces, produced:**

```swift
/// A series whose own list was read to its end without a gap, as a first read can show it already.
public struct OPDSFinishedSeries: Sendable {
    public let series: Series
    public let volumes: [Volume]
    /// The libraries it was found in so far.
    public let libraries: [OPDSLibrary]
}
// OPDSAdapter.buildLibraryIndex, new last parameter. Called in order and from any thread; the crawl waits for it.
seriesFinished: (@Sendable (OPDSFinishedSeries) -> Void)? = nil
```

Decisions:

1. The candidate is the outermost list that is one series (`isInSeries`, with no such list open above it). It is judged after its pages and all lists below it are recorded.
2. It is handed over only if, since it was opened: `failedFeeds` and `unreadableItems` did not grow, no list was kept as unanswered, nothing was added to `beyondLimit` or `serversAtLimit`, and `hasCutOffGroup` did not become true. A later page read by itself (`isLaterPage`) is never a candidate. Lists that it set aside do not hold it back; their books come at the end.
3. Its books are the entries of `collected` that were recorded under it, in the order of `collected`. `normalize` on these has to give exactly one series, of `itemKind` `.series`. Otherwise all wait for the end.
4. Each series ID is handed over once in a crawl.
5. Without the closure nothing is gathered.

- [ ] **Step 1: Write the failing tests**
  - `testFinishedSeriesComesWhileTheLastListIsHeldBack`
  - `testSeriesOfTwoPagesComesOnceAndWhole`
  - `testBooksOfAPreviewGroupWaitForTheirSeries`: "Latest Books" has one of three books; the series comes once, with three.
  - `testSeriesWithAFailedPageIsNotHandedOver` (review focus 1): once with 500, once without an answer; in the second case the later round reads the page and the index has the books.
  - `testListWithBooksOfTwoSeriesIsNotHandedOver`, `testBooksWithoutASeriesAreNotHandedOver`
  - `testSeriesInTwoLibrariesIsHandedOverOnce`: with the first library alone; the index has both.
  - `testFinishedSeriesMatchTheIndex`: for the Komga, Stump, Kavita and BookLore catalogs of the suite, every series handed over is in the index with the same ID, title and volumes.
- [ ] **Step 2: Run** `--filter OPDSClientTests`; the new tests fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter OPDSClientTests`; all pass. Apply by hand: handed over after the first page; the check for gaps left out; the check for one series left out.
- [ ] **Step 5: Commit** "Hand over each OPDS series as soon as it is read".

### Task 4: Save a batch

**Files:**
- Modify: `Sources/Storage/CatalogStore.swift` (`addCrawled`)
- Test: `Tests/StorageTests/StorageTests.swift`

**Interfaces, produced:**

```swift
/// Adds and updates series of a first read that is still under way. Moves, joins and removes nothing.
/// Once the task is cancelled it writes nothing more and throws `CancellationError`.
public func addFirstReadBatch(
    series: [Series], volumes: [Volume], sourceID: String,
    libraries: [OPDSLibrary], seriesLibraryIDs: [String: Set<String>]
) async throws
/// The servers in the IDs of a source's stored volumes. Empty when no ID holds an address. Unlike `volumeServers`, it
/// leaves out servers that only hold the files. Nil when a stored volume was last listed on another server than its
/// ID names, because a batch cannot tell then whether a book is that one.
public func volumeIDServers(sourceID: String) async throws -> Set<WebOrigin>?
/// The server in one volume's ID, or nil when that holds no address.
public static func volumeServer(ofVolumeID id: String, sourceID: String) -> WebOrigin?
```

The library rows and the loop over steps of about 200 volumes move out of `addCrawled` into private methods that both use. The batch passes `isComplete: false` and an empty `MovedVolumes`, so it prunes no library membership and keeps a stored volume in its series.

- [ ] **Step 1: Write the failing tests**
  - `testBatchesThenTheWholeCrawlGiveTheRowsOfTheCrawlAlone`: two databases, one with three batches before `addCrawled` and `finishCompleteCrawl`. Every column of `series`, `volumes`, `editions`, `opds_libraries` and `opds_library_series` is equal, apart from times of writing. One series is in two libraries and one book is named by another series only at the end.
  - `testBatchRemovesNothing`: stored volumes, series and memberships that the batch does not have stay.
  - `testCancelledBatchWritesNothing`
  - `testVolumeIDServers`: IDs with an address, with a URN, and of another source.
- [ ] **Step 2: Run** `--filter StorageTests`; the new tests fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter StorageTests` and `--filter AddressedVolumesTests`; all pass. Apply by hand: `isComplete: true` in the batch.
- [ ] **Step 5: Commit** "Add a save for the series of a first read".

### Task 5: Save and show batches during a first read

**Files:**
- Create: `Sources/AppUI/FirstReadBatches.swift`
- Modify: `Sources/AppUI/AppRouter.swift` (`crawlAndStoreCatalog`, the place where the reader closes)
- Test: create `Tests/AppUITests/FirstReadBatchesTests.swift`; `Tests/AppUITests/FirstReadTests.swift`

**Interfaces, consumed:** `OPDSFinishedSeries` and `seriesFinished:` (Task 3); `addFirstReadBatch`, `volumeIDServers`, `volumeServer(ofVolumeID:sourceID:)` (Task 4).

**Interfaces, produced:**

```swift
@MainActor final class FirstReadBatches {
    /// `save` throws when the batches have to end. `show` reloads Library and returns how long that took, or nil
    /// when a book is open and nothing was shown.
    init(
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        save: @escaping @MainActor ([OPDSFinishedSeries]) async throws -> Void,
        show: @escaping @MainActor () -> Duration?
    )
    nonisolated func add(_ finished: OPDSFinishedSeries)
    /// Takes in that Library was reloaded, for whatever reason, and how long that took. When the reader closes,
    /// `AppEnvironment.showSavedBatches()` reloads it for what was saved while a book was open.
    func libraryDidReload(in duration: Duration)
    /// Takes no more, waits for a save under way, and returns. What is not saved yet is left to the final save.
    func end() async
}
```

Decisions:

1. The first batch goes one second after the first series is there. The next goes five seconds after the last was shown (or saved, if a book is open), or ten times the last reload if that is longer. A batch has all that is there; with nothing there, the next series starts it at once if the wait is over.
2. Whether a read has batches is decided where `isFirstRead` is, before the crawl and any save: the marker is set, `pendingServerMove(ofSourceID:)` is nil, and `formerAddresses` has no address but the present one.
3. `volumeIDServers` is read before the first batch. If it is nil, there are no batches. If it is not empty and a batch has a volume on a server that is not in it, the batches end.
4. `noteAddress` runs before the first batch, on the main actor and after a check for cancellation.
5. The batches are cancelled with the refresh's task (`withTaskCancellationHandler`), so an edit or a deletion ends them at once. `end()` runs before `addCrawled` and on every other way out of the crawl.
6. A save that throws ends the batches and is logged. The read goes on, and the final save tells of the fault.
7. `show` calls `reloadFromStore(preservingLibraryMembership: true)`. The log says for each batch how many series it had and how long the save and the reload took, without names.
8. After a read that failed or was cut off, what was saved is shown.

- [ ] **Step 1: Write the failing tests**
  - In `FirstReadBatchesTests`, with a `sleep` that the test controls: the first batch after 1 s; the next after 5 s; after a reload of 0.8 s, 8 s; with a book open saved and not shown, then shown at the reload when it closes, which `libraryDidReload(in:)` tells; a failed save ends the batches; `end()` waits for a save under way.
  - In `FirstReadTests`: a series is in `environment.series` while the last list is held back; a later refresh with a new series shows it only at the end; the marker is read before any save (a first read whose batches are saved and whose last list then fails leaves a record with `isOnFirstRead`); no batches with a pending server move, nor with a former address; batches end when a second try finds a book on a new server, and that book is there once at the end.
  - Source edited, and source deleted, while a batch is held in its save (review focus 2): after a deletion no row, no former address and no marker.
  - The address is changed after two batches: the next refresh finds the books of the batches again, with their places.
  - A book of a batch gets a place and a download before the read ends (review focus 3): both are there after the final save.
  - A read is cut off after a batch, the environment is made again, and the server has dropped one saved series (review focus 4): it is still there after one complete refresh and gone after the second, and no book is there twice.
- [ ] **Step 2: Run** `--filter FirstReadBatchesTests` and `--filter FirstReadTests`; the new tests fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the two suites, `--filter OPDSRefreshTests` and `--filter OPDSSourceMoveTests`; all pass. Apply by hand: batches also without the marker; `noteAddress` only at the end; the marker read after the crawl; no cancellation of the batches.
- [ ] **Step 5: Commit** "Show the series of a new OPDS source while it is read".

### Task 6: Hold new series back while Library is scrolled down

Task 1 found that nothing keeps the covers still in every case (iOS 26.5): with `scrollPosition(id:)` they still jump during a drag or a fling, and on the iPad a change of source from the middle leaves a blank page. So a batch is not shown while Library is scrolled down.

**Files:**
- Create: `Sources/AppUI/ScrolledDown.swift`
- Modify: `Sources/AppUI/LibraryView.swift` (`libraryScrollView`), `Sources/AppUI/AppRouter.swift` (`showSavedBatches`, one property)
- Test: `Tests/AppUITests/FirstReadTests.swift`, `Tests/AppUITests/FirstReadBatchesTests.swift`, `Tests/AppUITests/LibrarySearchTests.swift`

**Interfaces, produced:**

```swift
extension View {
    /// For the content of a scroll view. Calls `action` when the view leaves its top or is back there.
    func onScrolledDownChange(_ action: @escaping @MainActor (Bool) -> Void) -> some View
}
// AppEnvironment
/// Whether Library is scrolled away from its top, so that series put in above would move what the person looks at.
@ObservationIgnored var isLibraryScrolledDown = false
/// There since Task 5. Reloads Library once for all batches that it does not show yet. Does nothing while a book is
/// open, and from now on while Library is scrolled down.
func showSavedBatches()
```

Decisions:

1. `onScrolledDownChange` works from iOS 17 and is built like `PullReturn`: a view of no height in the content that observes `contentOffset` of the scroll view around it. Library counts as scrolled down when it stands more than 44 points below its top, and as back when it stands within 1 point of it, so that a small shift does not flicker. A pull below the top does not count.
2. The value changes at most when one of these limits is crossed, and it is not observed by any view, so that scrolling redraws nothing.
3. The check stands in the guard of `showSavedBatches()`, which the `show` of the batches goes through as well. In the closure of `show` alone, closing the reader would pass it by. Both ends, the reader's close and the return to the top, call `showSavedBatches()`.
4. While Library is out of sight but comes back where it stood (another tab, a series' page, the reader), the value stays as it is: a reload meanwhile moves the covers, and can leave a search blank. Only when its scroll view is taken out for good does the value go back to false.
5. Any other reload of Library, and that at the end of the read, shows everything, as today.
6. Coming back to the top must not hitch: the reload begins after the scroll view has come to rest there, not in the middle of a fling to the top.

- [ ] **Step 1: Write the failing tests** (review focus 5)
  - A batch with `isLibraryScrolledDown` is saved and not in `environment.series`; once it is false and `showSavedBatches()` runs, it is. With a book open as well, both have to end.
  - A read that ends while Library is scrolled down shows everything.
  - With one OPDS library chosen, a batch adds its new series to what Library shows for that library. A batch during an open search leaves the results in place.
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Run** the three suites and `--filter LibraryRefreshButtonTests`; all pass. Apply by hand: the check only in the closure of `show`; the value left true when Library goes away.
- [ ] **Step 4:** With a simulator slot, a real first read against the test catalog on iPhone and iPad: at the top series come in; scrolled down, in a drag and in a fling the covers stay; back at the top the held series come in without a hitch; a pull, a change of chip and sort order, a search, and a series' page opened and closed meanwhile.
- [ ] **Step 5: Commit** "Hold new series back while Library is scrolled down".

### Task 7: Docs

**Files:** `clients/ios/README.md` ("Refreshing an OPDS source", with the line "The series appear once the whole catalog is read"), `Sources/OPDSClient/CrawlPauses.swift` (the comment on `maxInAll`), the spec (a section "Changed while PR 3 was built"), `docs/status.md` (O967)

- [ ] **Step 1:** README: what appears early, what waits for the end, and that a later refresh shows its changes at the end.
- [ ] **Step 2:** The spec: the crawl hands over single series through a closure that returns at once, and the app forms the batches, so that a save does not hold up the requests and a slow list does not hold up a batch. Add what else changed.
- [ ] **Step 3:** O967 closed as `AGENTS.md` asks: its row, the "are now closed ... leaving" sentence, and the open counts in both places.
- [ ] **Step 3b:** Two items opened, with Davey's yes of 2026-12-24, from the check of the app (Task 6, step 4). O995: Library crashed once on the iPad simulator (iOS 26.5) after a change to All Libraries from far down; the crash log shows a tile of `LibraryView.seriesGridSection` built off the main thread by SwiftUI's asynchronous rendering; not seen in 30 more tries; why is not known. O996: Library is blank after a change from far down to a much shorter list (a search with one result, an empty source) until one scrolls to the top; the app from before this branch does it too; new is only that a first read's series wait until then or until the read ends. All counts are made anew after the last rebase.
- [ ] **Step 4:** `node scripts/check-comments.mjs` passes. **Commit** "Document the batches of a first read, close O967 and open O995 and O996".

## After the tasks

The controller does these: a review of the whole branch with its findings to Davey; the gate `scripts/check-all.sh --local-only` in a slot from the coordinator; Davey's try on the iPad with a new source through `scripts/try-app.mjs`, after a yes to the install; the time to the first series and the times per batch in `docs/notes.md`. Then the pull request: "Show the series of a new OPDS source while it is read (closes O967)".
