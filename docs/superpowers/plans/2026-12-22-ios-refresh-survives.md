# iOS refresh that starts, survives and is visible: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A refresh of an OPDS source survives slow requests and a locked screen, keeps the screen on when the person asked for it, and a new source is read at once and says so.

**Architecture:** `OPDSAdapter` gets a patience for requests without an answer, keeps the lists that got none and reads them again, and waits on a closure while the app is not in front. `AppEnvironment` supplies that closure from a `ForegroundGate`, works out when the screen stays on, and owns the start and the state of every refresh, so the views only show it.

**Tech stack:** Swift 6, SwiftUI, Swift Testing, SwiftPM package `clients/ios/Packages/TaiyakuKit` (iOS 17, macOS 14 for tests). Paths below are relative to that package unless they start with `clients/` or `docs/`.

**Spec:** `docs/superpowers/specs/2026-12-22-ios-progressive-refresh-design.md`. This is its PR 1: goals 3, 4, 5 and 7. Goals 1, 2 and 6 (batches, counts, notice texts) are not part of it.

## Global constraints

- Tries and limits, from the spec: a request that others depend on (the first list, the list of libraries, the next page of a list) gets 3 tries of 12, 30 and 30 s with pauses of 2 and 5 s; any other list gets 2 tries of 12 and 30 s with a pause of 1 s. After six lists in a row without an answer the next ones get one try. `maxUnansweredInARow` stays 12 and counts lists, not tries.
- An answer is believed, even 401 or 500. Only `OPDSCrawlGaps.isLostConnection` gets another try, and only on the source's own server. The `Retry-After` rules stay as they are.
- At most six requests at once, as now.
- Nothing changes in what a refresh removes, moves or joins. Notices keep today's titles and texts.
- UI text says "directory", never "folder". Comments say why, never what the code used to do (`scripts/check-comments.mjs`).
- Tests run one at a time: `swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`. A run of the whole package needs a turn from the PR coordinator; single suites do not.
- Before a new test is trusted, the defect it names is applied by hand and the test is seen to fail.
- No test waits for real pauses: crawls in tests that meet failures use `OPDSCrawlPatience.withoutPauses`.

## Review focus

1. The source is edited or deleted while its crawl waits for the app to come back: the wait ends at once and nothing is written. (Task 3)
2. The app leaves the front while a linked server is being asked: that lost request is asked again and does not make the refresh partial, though linked servers otherwise get one try. (Task 3)
3. A series that two libraries lead to loses its connection once: after the second reading it is in both. (Task 2)
4. The own server refuses the sign-in in the middle of a crawl (401 on every list): the crawl ends after a bounded number of requests and gives the server's answer as the reason, not a lost connection. (Task 2)
5. A new source's server is down: each return to the app asks again, but one return never starts two reads of it. (Task 5)

---

### Task 1: More patience for requests without an answer

**Files:**
- Create: `Sources/OPDSClient/OPDSCrawlPatience.swift`
- Modify: `Sources/OPDSClient/OPDSAdapter.swift` (`init`, `effectiveMetadataTimeout`, `requestFeed`, `fetchFeed` and its four callers)
- Modify: `Sources/AppUI/AppRouter.swift` (`makeOPDSAdapter`)
- Test: `Tests/OPDSClientTests/OPDSClientTests.swift`, beside `testCrawlAsksAgainWhenAConnectionIsLost`; `Tests/AppUITests/OPDSRefreshTests.swift` (`OPDSLibrary`)

**Interfaces, produced:**

```swift
public struct OPDSCrawlPatience: Sendable {
    public static let standard: OPDSCrawlPatience
    /// As many tries, without the pauses between them.
    public static let withoutPauses: OPDSCrawlPatience
    /// The pauses before each further try. Empty once six lists in a row got no answer.
    func pauses(isNeeded: Bool, unansweredInARow: Int) -> [Duration]
}
// OPDSAdapter
public init(…, metadataTimeout: TimeInterval = …, patience: OPDSCrawlPatience = .standard)
private func fetchFeed(url:isOnOwnServer:pauses: [Duration], authHeader:traffic:) async throws -> Result<OPDSFeed, any Error>
// AppEnvironment
internal var opdsCrawlPatience: OPDSCrawlPatience = .standard   // makeOPDSAdapter passes it on
```

- [ ] **Step 1: Write the failing tests** (the stub records `request.timeoutInterval` by path)
  - `testARequestWithoutAnAnswerIsAskedAgain`: `/opds`, a next page `/opds?page=2` and a list `/a` each time out until their last try. The recorded limits are `[12, 30, 30]` for the first two and `[12, 30]` for `/a`, and the crawl is complete.
  - `testOneSlowRequestLeavesNoGap`: `/opds` and `/a` time out once each; `index.isComplete` and one volume.
  - `testAnAnswerIsBelieved` over 401, 404, 500 and a 503 without `Retry-After`: a list that answers so is asked once.
  - `testAfterSixListsWithoutAnAnswerTheNextGetOneTry`: 40 lists that time out. No more than 17 of them are asked, and at least one is asked only once.
  - `testPauses`: `pauses(isNeeded: true, unansweredInARow: 5) == [.seconds(2), .seconds(5)]`, `(false, 5) == [.seconds(1)]`, `(true, 6)` and `(false, 6)` empty; `withoutPauses` has the same counts, all zero.
  - Change `testCrawlAsksAgainWhenAConnectionIsLost`: the counts become the new ones for its three paths.
- [ ] **Step 2: Run** `--filter OPDSClientTests`; the new tests fail.
- [ ] **Step 3: Implement.** Tries without an answer and the waits a server asks for are counted apart, so that one does not use up the other. The first try's limit is `metadataTimeout`, a later one's `max(metadataTimeout, 30)`, both still capped by the session's own. Check that `AuthenticatedSessionPool`'s sessions allow 30 s. The pause is a cancellable `Task.sleep`. Linked servers get `[]`.
- [ ] **Step 4: Log** with `Logger(subsystem: "dev.taiyaku", category: "OPDSCrawl")`: each list at `.debug` (seconds, bytes, try, path as `.private(mask: .hash)`), and one `.notice` at the end of a crawl with the number of lists, the whole time, the median, the slowest, and how many got no answer. No name, address or host in the clear.
- [ ] **Step 5:** `OPDSLibrary` sets `environment.opdsCrawlPatience = .withoutPauses`; do the same where another test's OPDS server fails on purpose (search `Tests/AppUITests` for `kind: .opds` with failing stubs).
- [ ] **Step 6: Run** `--filter 'OPDSClientTests|OPDSTimeoutTests|OPDSRefreshTests'`; all pass, and no test is slower for a pause. Commit.

### Task 2: Read again the lists that got no answer

**Files:**
- Modify: `Sources/OPDSClient/OPDSAdapter.swift` (`CrawlState`, `buildLibraryIndex`, `crawlNextPages`, `crawl`, `reserveNextChild`)
- Test: `Tests/OPDSClientTests/OPDSClientTests.swift`

**Interfaces, produced:** inside `OPDSAdapter` only.

```swift
/// A list that got no answer, with its place in the catalog.
private struct UnansweredList { let target: NavigationTarget; let depth: Int; let parentFeedURLKeys: [String]; let error: (any Error)? }
// CrawlState
private(set) var unanswered: [UnansweredList]
// OPDSAdapter
private func readUnansweredAgain(authHeader:state: inout CrawlState) async throws
```

Decisions:

1. A list of the own server is kept, not counted as failed, when it got no answer or was skipped because the app had given up on that server. `target.seriesContext` is the resolved one, so the parent's name is not lost.
2. A next page is kept as a target with the page's address and its list's attributes, at the list's depth. A root page is kept at depth -1, and counted as failed instead when libraries are found, because the lists beside the libraries are chosen before. The list of libraries and its pages are not kept: what they lead to decides how all else is read.
3. A kept list stays in `visitedURLs` until its round, so that no other link reads it under another name. Its pending library IDs stay where they are, and `recordLibraryMembership` that comes to a kept list on its way adds the library to the pending ones.
4. `readUnansweredAgain` runs after the main lists of each of the three branches (in the first before `hasFlatLibraryBooksWithoutSeries` is worked out), and once more after the lists set aside. A round reads all kept lists through `crawl`, grouped by depth and parent, and repeats while a round brought in at least one.
5. If the app has given up on the server, a round first asks for one list, with one try, and ends without an answer. The last round is left out if nothing was asked since the one before: in a catalog without lists set aside, "after the main lists" and "at the very end" are the same moment.
6. What is still kept at the end counts in `gaps.failedFeeds`, with `failureReason` from the first error; a list that was skipped has none of its own.

- [ ] **Step 1: Write the failing tests**
  - `testAListWithoutAnAnswerIsReadAgainInItsPlace`: `/s/2` of three series fails for its two tries and then answers. Complete; the series keeps the name of its link, though a flat list set aside holds its book too.
  - `testANextPageWithoutAnAnswerIsReadAgain`: page 2 of a series and page 2 of the list of series fail three times each and then answer. Same rows as a crawl without failures.
  - `testAListReadAgainKeepsBothItsLibraries` (review focus 3): two libraries lead to one series whose list fails twice; `seriesLibraryIDs` has both.
  - `testACrawlGoesOnWhenTheServerComesBack`: 30 series; from the 5th on nothing answers until the app has given up on the server, then everything does. Complete, 30 series.
  - `testACrawlOfAServerThatStaysSilentEnds`: silent from the 5th of 40 lists on. `failedFeeds` is the number not read, and at most two requests come after the app has given up.
  - `testAServerThatRefusesTheSignInMidwayIsNamedAsTheReason` (review focus 4): 401 from the 5th of 40 lists on; the reason is "The server refused access.", and no more than 19 lists are refused.
  - `testLimitReachedWhileReadingAgainIsReported`: `maxFeeds` is used up when the round begins; `reachedLimit` is true.
  - `testCrawlAsksAgainWhenAConnectionIsLost`: `/lost` is now asked 4 times, two in its place and two in the round.
- [ ] **Step 2: Run** `--filter OPDSClientTests`; the new tests fail.
- [ ] **Step 3: Implement** by the decisions above. Until Task 3 removes it, `gaps.lostConnection` is true when a kept list is still missing at the end.
- [ ] **Step 4: Run** `--filter 'OPDSClientTests|OPDSRefreshTests'`; all pass. Commit.

### Task 3: Go on after the app was suspended

**Files:**
- Create: `Sources/AppUI/ForegroundGate.swift`, `Tests/AppUITests/ForegroundGateTests.swift`
- Modify: `Sources/OPDSClient/OPDSAdapter.swift` (`buildLibraryIndex`, `fetchFeed`, `CrawlTraffic`), `Sources/OPDSClient/OPDSLibraryIndex.swift` (remove `lostConnection`)
- Modify: `Sources/AppUI/AppRouter.swift` (`isInForeground`, `backgroundEntryCount`, `handleForegroundActivation`, `refreshOnForegroundIfNeeded`, `didEnterBackground`, `crawlAndStoreCatalog`)
- Test: `Tests/AppUITests/OPDSRefreshTests.swift`, `Tests/OPDSClientTests/OPDSClientTests.swift`

**Interfaces, produced:**

```swift
@MainActor final class ForegroundGate {
    private(set) var isOpen: Bool            // true at first
    private(set) var departures: Int
    var didChange: (@MainActor () -> Void)?  // Task 4 uses it
    func open()
    func close()
    /// Returns once the app is in front, with how often it has left. Throws when the task is cancelled.
    func wait() async throws -> Int
}
// OPDSAdapter
public func buildLibraryIndex(rootURL:sourceID:authHeader:awaitForeground: @escaping @Sendable () async throws -> Int = { 0 }) async throws -> OPDSLibraryIndex
```

Decisions:

1. Every request of a crawl waits for the front, after any pause and right before it is sent. A try without an answer during which the app left (the number from `awaitForeground` differs) does not count, on a linked server either; it is asked again once the app is back.
2. `handleForegroundActivation` and `refreshOnForegroundIfNeeded` open the gate before anything else, the former before it joins an activation under way.
3. In `crawlAndStoreCatalog` the branch on `lostConnection` goes, and the `catch` adds to `interruptedOPDSRefreshes` only when the catalog was read and not saved after the app had left.
4. The gate replaces `isInForeground` and `backgroundEntryCount`.

- [ ] **Step 1: Write the failing tests**
  - Gate: opens for all waiters; `wait()` on an open gate returns at once; a cancelled waiter throws `CancellationError` and the others stay; `departures` counts each `close()` of an open gate once.
  - `interruptedRefresh` becomes "A refresh that the app left goes on when it is back, and reads nothing twice" for `/opds` and `/series/a`: in the background no request is sent after the lost one, no notice, and the refresh has not ended; after `handleForegroundActivation()` it ends without an error, with both series and 4 requests in all.
  - "Two series lost in the background are read when the app is back": two gates; no notice, no second full read (`/opds` asked once).
  - "A return while the first activation still runs lets its refresh go on": the crawl runs inside `handleForegroundActivation()`, the app leaves and returns through `handleForegroundActivation()`; both end. `.timeLimit(.minutes(1))`.
  - "A source that is deleted, or edited, while its refresh waits ends the wait" (review focus 1): no request to the old address afterwards, no rows, no record.
  - "A linked server's list that the app left behind is asked again" (review focus 2): complete, no notice.
  - "A refresh whose save failed after the app left is done again on return": a trigger makes the save fail, as in `sourceCannotBeDeleted`.
  - `returnDuringInterruptedRefresh`: 4 requests (one that does not count, then three), one notice. `interruptedRefreshBesideATaiyakuSource` and `interruptedRefreshDoesNotWaitForTaiyakuSync`: the crawl that waited goes on itself, and does not wait for `/api/me`.
  - The tests on answers in a refresh the app left (malformed entry, failing list, linked server gone, 503) keep their meaning.
- [ ] **Step 2: Run** `--filter 'ForegroundGateTests|OPDSRefreshTests'`; the new tests fail.
- [ ] **Step 3: Implement** by the decisions above.
- [ ] **Step 4: Run** `--filter 'ForegroundGateTests|OPDSRefreshTests|OPDSClientTests|OfflineResilienceTests|OPDSDirectionTests|CredentialScopeTests'`; all pass. Commit.

### Task 4: Keep the screen on during a refresh the person asked for

**Files:**
- Create: `Sources/AppUI/ScreenAwake.swift`, `Tests/AppUITests/ScreenAwakeTests.swift`
- Modify: `Sources/AppUI/AppRouter.swift` (`activeOPDSRefreshes`, `opdsRefreshesAskedFor`, `deleteSource`)

**Interfaces, produced:**

```swift
/// The only code that sets isIdleTimerDisabled.
@MainActor final class ScreenAwake {
    enum Reason: Hashable { case refresh }
    init(apply: @escaping @MainActor (Bool) -> Void = ScreenAwake.setIdleTimer)
    private(set) var reasons: Set<Reason>
    func set(_ reason: Reason, holds: Bool)   // calls apply only when "any reason" changes
}
// AppEnvironment
internal var screenAwake = ScreenAwake()
```

The reason holds while the gate is open and a source in `opdsRefreshesAskedFor` has an entry in `activeOPDSRefreshes`. It is worked out in one method, called from `didSet` of both and from `ForegroundGate.didChange`. Nothing else sets it. `deleteSource` also takes the source out of `opdsRefreshesAskedFor`. Outside UIKit `setIdleTimer` does nothing.

- [ ] **Step 1: Write the failing tests**, each reading `screenAwake.reasons` while a gate holds the crawl: on for `refreshSource` and `refreshAllSources()`; off for an automatic refresh, and on once the person asks during it; off after the end, a failure, an edit whose new refresh has ended, a deletion, and in the background, and on again after the return; with two sources, on until the second ends. `apply` is called once for each change.
- [ ] **Step 2: Run** `--filter ScreenAwakeTests`; they fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter 'ScreenAwakeTests|OPDSRefreshTests'`; all pass. `rg isIdleTimerDisabled clients/ios` finds one place that sets it. Commit.

### Task 5: Read a new source at once, on every path

**Files:**
- Modify: `Sources/AppUI/AppRouter.swift` (`storeSource`, `deleteSource`, `refreshOnForegroundIfNeeded`, `refreshAllSources`, `isDueForRefresh`, `refreshSourceInternal`), `Sources/AppUI/SourcesView.swift` (`SourceEditorSheet.save`), `Sources/Storage/CatalogStore.swift` (one new method)
- Create: `Tests/AppUITests/FirstReadTests.swift`

**Interfaces, produced:**

```swift
// AppEnvironment
/// Saves a source, then starts its refresh, which goes on when the caller is gone.
@discardableResult
public func saveAndRefresh(_ save: () async throws -> Source) async throws -> Source
/// The sources whose first read has not been saved yet, by ID.
private(set) var unfinishedFirstReads: Set<String>   // UserDefaults "dev.taiyaku.unfinishedFirstReads.v1"
// CatalogStore
public func hasSeries(sourceID: String) throws -> Bool   // EXISTS, series with only EPUBs included
```

Decisions:

1. `saveAndRefresh` runs `save` in the caller's task, so Cancel during a key request still saves nothing. Once `save` has returned, the refresh starts in a task of its own, whatever became of the caller. The sheet passes either save call and then only closes; its `isDisappeared` check stays for `dismiss()` alone.
2. The marker is set in `storeSource` for a new source that is not local, and in `refreshSourceInternal` when `hasSeries` is false. It is cleared when `fetchAndStoreCatalog` returns without an error, a partial read included, and by `deleteSource`.
3. Within the minute after another refresh, a return reads the interrupted sources and those with the marker that are due by their record. Outside it the second pass stays for interrupted ones alone, so one return never reads a source twice. `onlyInterrupted` becomes `onlyUnfinished`.

- [ ] **Step 1: Write the failing tests**
  - "A source is read though the sheet that added it has gone": the caller's task is cancelled right after `save` returns; the series appear. For `.opds` and `.taiyaku`.
  - "Cancelling before the save adds nothing and reads nothing".
  - "A return within the minute reads a source whose first read is not done": source A refreshed at `start`, B added with `saveSource` only; `refreshOnForegroundIfNeeded(now: start + 30)` asks B and not A.
  - "A new source whose server is down is asked for once per return" (review focus 5): root times out; each return sends 3 requests to B.
  - "The marker": set after adding; kept after a failed read; gone after a complete and after a partial one, and after deletion; kept by a second `AppEnvironment` on the same defaults; a source with only EPUBs does not get it back.
- [ ] **Step 2: Run** `--filter FirstReadTests`; they fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter 'FirstReadTests|OPDSRefreshTests|OfflineResilienceTests|DirectionCoordinatorTests|AppUITests.AppUITests'`; all pass. Commit.

### Task 6: Show that a source is being read

**Files:**
- Modify: `Sources/AppUI/AppRouter.swift` (`refreshSourceInternal`, `saveAndRefresh`), `Sources/AppUI/SourcesView.swift` (row, `refresh`, `testConnection`), `Sources/AppUI/LibraryView.swift` (`LibraryEmptyState`, `emptyView`)
- Test: `Tests/AppUITests/FirstReadTests.swift`, `testLibraryEmptyStateDistinguishesEmptyScopeFromActiveFilters` in `AppUITests.swift`

**Interfaces, produced:**

```swift
// AppEnvironment, observable
public func isRefreshing(_ source: Source) -> Bool
public func sourcesBeingRead(in scope: LibraryScope) -> [Source]   // in the order of sources
// LibraryEmptyState
case readingSources(names: [String])
public func whileReading(_ names: [String]) -> LibraryEmptyState   // changes only .emptyScope, and only if names is not empty
```

Copy:

| Where | Text |
|---|---|
| Row in Sources, under the address, with the small spinner in place of the refresh button | `Stump: reading the catalog` |
| Empty Library, title | `Reading “Stump”`; two: `Reading “Komga” and “Stump”` (`ListFormatter`) |
| Empty Library, text for one source | `Its series appear here once the whole catalog is read.` |
| Empty Library, text for more | `Their series appear here once each catalog is read.` |

The state is kept per source as a count, because two refreshes of one source can overlap, and every path that refreshes a source goes through it. `SourcesView` keeps its own state for the connection test only. While a source is being read its row hides the last result and the last problem. The empty Library shows no Refresh button then. `emptyView` applies `whileReading` itself, because the snapshot is made before.

- [ ] **Step 1: Write the failing tests:** `isRefreshing` is true from the return of `saveAndRefresh` until the end, for `refreshAllSources` and an automatic refresh too, and false after a failure, a deletion and an edit whose refresh has ended; with two overlapping refreshes, until the second ends. `sourcesBeingRead` for `.all`, `.source`, `.opdsLibrary` and `.taiyakuLibrary`. `whileReading` leaves the search and filter states alone. Titles and texts as in the table.
- [ ] **Step 2: Run** the two suites; they fail.
- [ ] **Step 3: Implement.** `isRefreshing` must be true before `saveAndRefresh` returns, so that no frame says "Pull down to refresh".
- [ ] **Step 4: Run** `--filter 'FirstReadTests|AppUITests.AppUITests'`, then build the app for the simulator as `clients/ios/README.md` says. Commit.

### Task 7: Docs

**Files:** `clients/ios/README.md` ("Refreshing an OPDS source"), `docs/status.md`, `docs/notes.md`.

- [ ] **README:** new bullets for the tries and limits, going on after a suspension, the screen, and the first read of a new source. Changed: "The app also refreshes by itself" (a source whose first read is not done does not wait for the minute). The other rules stay.
- [ ] **status.md:** open the item with the number agreed with the PR coordinator (O967 on 2026-12-22): an OPDS library shows nothing until its whole catalog is read. It says what this PR did and that counts, notice texts and batches remain. Update the counts that `AGENTS.md` names.
- [ ] **notes.md:** "iOS: first read of a Stump and a Komga source (2026-12-22)", with the times from the iPad before this change, marked as such.
- [ ] **Run** `scripts/check-all.sh --local-only` with its output in a log file, and quote its closing line. Commit.

## After the tasks

1. The whole package once, in a turn agreed with the PR coordinator.
2. A review of the whole branch against `origin/main`, all findings fixed, minors and nits included.
3. The results go to the owner. Nothing is pushed or opened before they say so.
