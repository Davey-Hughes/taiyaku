# iOS: cancel the refresh of one OPDS source: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A person can cancel the refresh of one OPDS source, and the app then leaves that source alone for a day unless they refresh it.

**Architecture:** `OPDSRefreshRecord` stores the time of a cancel and is not due for 24 hours after it. `AppEnvironment.cancelRefresh(of:)` cancels the source's task and keeps hold of it until it has ended, so that a new read can wait for it. The menu in Sources and the list behind Library's button call that method.

**Tech stack:** Swift 6, SwiftUI, GRDB, Swift Testing, SwiftPM package `clients/ios/Packages/TaiyakuKit`. Paths are relative to that package unless they start with `clients/` or `docs/`.

**Spec:** `docs/superpowers/specs/2026-12-24-ios-cancel-source-refresh-design.md`. This is one PR, and it closes O1004.

## Global constraints

- OPDS sources only. Nothing changes for Taiyaku sources.
- The wait is 24 hours from the cancel. A time in the future counts as due.
- New fields of `OPDSRefreshRecord` are optional, and no stored key is renamed: a record that does not decode loses its missed volumes.
- Exact texts: `Cancel Refresh` (menu), `Cancel` (list), `Cancel refresh of <name>` (VoiceOver), `Cancelled at 14:05. The app reads it again after a day, or when you refresh.`, and on a later day `Cancelled on 24 Dec at 14:05. The app reads it again after a day, or when you refresh.`
- No confirmation, no notice and no alert for a cancel.
- Changes in `AppRouter.swift` stay small. Say "directory", never "folder". Comments say why, never what the code used to do (`scripts/check-comments.mjs`).
- Tests: `swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`. The whole package, an app build, a simulator and the gate need a slot from the PR coordinator, which the controller asks for.
- Before a new test is trusted, its defect is put in by hand and the test is seen to fail. The report names each defect and the failure.
- Subagents delete nothing, push nothing and install nothing on a device.

## Review focus

1. iOS closes the app during the read that a person asked for after a cancel: the next launch does not wait out the day, and reads a source that no refresh has read yet, even in part. (Task 2)
2. A second tap on Cancel while the read is still ending: nothing more happens, and a refresh asked for in between is not cancelled with it. (Task 2)
3. A notice from before the refresh was open in Library: it comes back unchanged, and is not announced as new. (Task 2)
4. The source's address was changed for a moved server and its first read there is cancelled: after the next refresh each book is there once, with its place. (Task 2)
5. The cancelled source was the only one being read: `isRefreshing` ends, so Library's button is the arrow again. (Task 2)

---

### Task 1: The record of a cancel

**Files:**
- Modify: `Sources/AppUI/OPDSRefresh.swift` (`OPDSRefreshRecord`), `Sources/AppUI/SourcesView.swift` (`sourceRow`)
- Create: `Tests/AppUITests/CancelRefreshTests.swift`
- Modify: `Tests/AppUITests/OPDSRefreshTests.swift` (three uses of `remark`)

**Interfaces, produced:**
- `private(set) var cancelledAt: Date?`
- `mutating func noteCancel(at date: Date, isFirstRead: Bool)`
- `mutating func noteReadAfterCancel()`, which clears `cancelledAt` and nothing else
- `func remark(now: Date = .now, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) -> String?`, in place of the property

Decisions: a first read without a problem is kept in `wasOnFirstReadBeforeEdit`, whose comment then names both reasons; the name stays, because it is a stored key. `afterEdit` leaves `cancelledAt` out. The cancel's text comes before the other remarks and uses `Date.timeAndDay`.

- [ ] **Step 1: Write the failing tests** in a new `@MainActor @Suite(.timeLimit(.minutes(1))) struct CancelRefreshTests`:

```swift
@Test("A cancelled source is due again after a day, and when the clock was set back")
func dueAfterACancel() {
    var record = OPDSRefreshRecord()
    let start = Date(timeIntervalSinceReferenceDate: 788_000_000)
    record.noteCancel(at: start, isFirstRead: true)
    #expect(!record.isDue(at: start))
    #expect(!record.isDue(at: start + 24 * 3600 - 1))
    #expect(record.isDue(at: start + 24 * 3600))
    #expect(record.isDue(at: start - 1))
    #expect(record.isOnFirstRead)
    record.noteReadAfterCancel()
    #expect(record.isDue(at: start) && record.isOnFirstRead)
    #expect(record.remark() == nil)
}
```

  Three more, with these assertions:
  - `cancelKeepsTheRest`: after `noteMissing(["gone"], isComplete: true)` and a cancel, the record is encoded and decoded; `noteMissing(["gone"], isComplete: true) == ["gone"]`. A problem from before keeps `isNotice`, and one that was closed stays closed.
  - `textOfACancel`: with `en_GB` and Asia/Tokyo, both exact texts above, also when `lastTryGotNoAnswer` is true.
  - `recordOfAnEarlierVersion`: `{"crawledAt":788000000,"wait":12,"missedVolumes":[],"closed":[]}` decodes with `cancelledAt == nil`.
- [ ] **Step 2:** Run `--filter CancelRefreshTests`. Expected: it does not compile, as `noteCancel` is missing.
- [ ] **Step 3:** Implement the interfaces, and change the callers of `remark`.
- [ ] **Step 4:** Run `--filter CancelRefreshTests` and `--filter OPDSRefreshTests`. Expected: PASS.
- [ ] **Step 5:** Commit: "Keep the time of a cancelled refresh in an OPDS source's record on iOS".

### Task 2: Cancelling a read

**Files:**
- Modify: `Sources/AppUI/AppRouter.swift` (`endWorkOnSource`, `refreshAllSources`, `isDueForRefresh`, `fetchAndStoreCatalog`, `crawlAndStoreCatalog`)
- Test: `Tests/AppUITests/CancelRefreshTests.swift`; make `countOPDSSeries` in `FirstReadTests.swift` internal

**Interfaces:**
- Consumes: Task 1.
- Produces: `func cancelRefresh(of source: Source)`, `func canCancelRefresh(of source: Source) -> Bool` (OPDS, `isRefreshing`, and no entry in `endingOPDSRefreshes`), `private var endingOPDSRefreshes: [String: EndingRefresh]`, where `EndingRefresh` holds the task and the time of the tap

Decisions:

1. `cancelRefresh` does nothing without an entry in `activeOPDSRefreshes`. Otherwise it moves the entry to `endingOPDSRefreshes`, drops the source from `opdsRefreshesAskedFor` and `interruptedOPDSRefreshes`, and cancels the task. It does not touch `sourceRevisions`.
2. In `.opds` of `fetchAndStoreCatalog`, a read first waits for the entry in `endingOPDSRefreshes`, in a loop, then calls `checkUnchanged`, and only then joins or begins a task. Whoever sees the task end first removes its entry, after comparing the task.
3. The `catch` of `crawlAndStoreCatalog` writes `noteCancel(at:isFirstRead:)`, with the time of the tap, if the source is in `endingOPDSRefreshes` and its revision is the one from the start. It does so before it looks at `interruptedOPDSRefreshes` and leaves `opdsRefreshesAskedFor` alone, which can hold a newer request. If `feedCount` is set, the save had begun, and it calls `reloadFromStore()`, so that an open search runs again.
4. `crawlAndStoreCatalog` works out `isFirstRead` and then calls `noteReadAfterCancel()` on a record that has a cancel.
5. `isDueForRefresh` is false for a source in `endingOPDSRefreshes`, because its record is not written yet.
6. `endWorkOnSource` removes the entry, so a read after an edit does not wait, as today. The `formIntersection` at the end of a refresh of all also keeps the sources in `endingOPDSRefreshes` and in `leftOutOfRefreshAll`.

- [ ] **Step 1: Write the failing tests.** Gates come from `server.hold`, reads from `RefreshUnderWay`, and batches need `environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }`. The first in full:

```swift
@Test("A cancelled first read keeps its series, stays stopped for a day, and then has batches again")
func cancelledFirstRead() async throws {
    let library = try await OPDSLibrary()
    let (environment, source) = (library.environment, library.source)
    environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
    library.server.countOPDSSeries(["a", "last"])
    let gate = library.server.hold("/series/last")
    let first = RefreshUnderWay { try await library.refresh() }
    try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
    environment.cancelRefresh(of: source)
    let result = try await first.end()
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(library.seriesTitles == ["a"])
    #expect(!environment.isRefreshing && !environment.isRefreshing(source))
    #expect(environment.refreshNotices(for: .all).isEmpty && environment.lastErrorMessage == nil)

    let reads = library.server.requestCount(for: "/opds")
    try await library.comeBack(now: Date() + 23 * 3600)
    #expect(library.server.requestCount(for: "/opds") == reads)
    let next = RefreshUnderWay { try await library.comeBack(now: Date() + 24 * 3600 + 60) }
    try await eventually("The read has no batches") { environment.firstReadBatches[source.id] != nil }
    gate.open()
    try await next.end().get()
    #expect(library.seriesTitles == ["a", "last"])
    #expect(environment.unfinishedFirstReads == [])
}
```

  The others:

| Test | Setup | Assertions |
|---|---|---|
| `staysCancelledAfterARelaunch` | cancel, then a new `AppEnvironment` on the same database and defaults | no request at 23 hours, one at 24 hours and a minute |
| `cancelledLaterRefresh` | a good refresh of "a", then "b" is added and its list held; cancel | titles still `["a"]`; `lastGoodAt` unchanged |
| `cancelDuringTheSave` | a later refresh, `holdSaves(ofSeries: "b")`; cancel | ends with `CancellationError`; Library shows just what the store has; nothing removed |
| `othersGoOn` | two OPDS sources in a refresh of all, both held; cancel one | the other's series arrive, and it has no cancel |
| `refreshWhileTheCancelledReadEnds` | cancel and, without an `await` between, begin `refreshForRow` | the new read succeeds; two requests for `/opds`; `cancelledAt == nil` |
| `secondCancel` | cancel twice, begin a refresh, let the old read end | the refresh succeeds |
| `cancelAfterTheEnd` | cancel once the refresh has ended | `cancelledAt == nil`, and the row says "Synced at" |
| `changeAfterACancel(isDeleted:)` | cancel, then edit or delete before the read has ended | no `cancelledAt` in any record |
| `closedDuringTheNextFirstRead` | cancel a first read, refresh and hold it, then a new `AppEnvironment` | the return reads the source at once |
| `closedDuringTheNextLaterRead` | a good refresh of 50 series, cancel the next one, refresh and hold it, then a new `AppEnvironment` | no request at 61 seconds, one at an hour |
| `earlierNotice` | a notice from a partial refresh, taken by `takeNoticesToAnnounce`; refresh and cancel | the same notice is back, and `takeNoticesToAnnounce` returns none |
| `cancelAfterAMove` | `MovingLibrary`: read page 5, move the server, cancel its first read there, refresh | `contents()` has each book once, with its page |

- [ ] **Step 2:** Run `--filter CancelRefreshTests`. Expected: it does not compile, as `cancelRefresh` is missing.
- [ ] **Step 3:** Implement decisions 1 to 6.
- [ ] **Step 4:** Run the suites `CancelRefreshTests`, `OPDSRefreshTests`, `FirstReadTests`, `ScreenAwakeTests` and `OPDSSourceMoveTests`. Expected: PASS.
- [ ] **Step 5:** Commit: "Cancel the refresh of one OPDS source on iOS".

### Task 3: A pull after a cancel

**Files:** `Sources/AppUI/AppRouter.swift` (`refreshCurrentScopeForPull`, `ActivePull`, `refreshAllSources`, `runRefreshAllSources`), `Tests/AppUITests/CancelRefreshTests.swift`

**Interfaces:** consumes Task 2. Produces nothing for later tasks.

Decisions:

1. `cancelRefresh` counts the cancels of each source. `ActivePull` notes the counts by source ID for the sources in its scope, and a later pull joins only if they are the same.
2. A person's refresh of all that joins one under way also reads, through `refreshSeparately`, the OPDS sources that are cancelled (in `leftOutOfRefreshAll` or `endingOPDSRefreshes`, or with `cancelledAt` set); one that is being read again shares that read. It returns when both have ended.
3. The run under way leaves those sources out from then on, because it would otherwise read them a second time. The set of them is emptied when the run ends.

- [ ] **Step 1: Write the failing tests**, with `longestPull = .seconds(60)`:
  - `pullOnAllAfterACancel(isAutomatic:)`, for a run begun by a pull and by a return: two OPDS sources held, one cancelled, then a pull on all. The cancelled source is read again while the other is still held. Once both gates are open, each of its series is in Library, and it was read twice in all, not three times.
  - `pullOnTheSourceAfterACancel`: the same with the scope `.source(sourceID:)`.
  - `pullWithoutACancel`: a second pull on all still joins the first, with one request for each `/opds`.
- [ ] **Step 2:** Run `--filter CancelRefreshTests`. Expected: the first two FAIL, because the source is not read again. If the test on the single source passes already, keep it and say so.
- [ ] **Step 3:** Implement decisions 1 to 3.
- [ ] **Step 4:** Run the suites of Task 2 again, and `PullReturnTests`. Expected: PASS.
- [ ] **Step 5:** Commit: "Read a cancelled source again on a pull while others are read on iOS".

### Task 4: The menu, the list and the docs

**Files:**
- Modify: `Sources/AppUI/SourcesView.swift` (context menu of `sourceRow`), `Sources/AppUI/LibraryRefreshButton.swift` (`SourceReadList`)
- Modify: `clients/ios/README.md`, `docs/status.md`
- Test: `Tests/AppUITests/CancelRefreshTests.swift`

**Interfaces:** consumes `cancelRefresh(of:)` and `canCancelRefresh(of:)`.

- [ ] **Step 1:** Write `whatCanBeCancelled`: `canCancelRefresh` is true for an OPDS source that is being read, and false once it has ended and for a Taiyaku source that is being read. Put the defect in and watch it fail.
- [ ] **Step 2:** In the menu, add `Cancel Refresh` with the image `xmark.circle` right under `Refresh Catalog`, only while `canCancelRefresh` is true.
- [ ] **Step 3:** In `SourceReadList`, put a text button `Cancel` at the trailing edge of each line that can be cancelled, with an area to tap of at least 44 by 44 points. The line stays one combined element for VoiceOver, and the button is one of its own.
- [ ] **Step 4:** With a slot, on the simulators refresh-tryout-iphone and refresh-tryout-ipad: the menu while a source is read and when none is; the list with one source and with three, one of them Taiyaku; a long source name; the largest accessibility text size; the row after a cancel. Save screenshots in `~/.local/state/agents/taiyaku/ios-progressive-refresh/cancel-evidence/`, and read the button's name in the accessibility tree.
- [ ] **Step 5:** In `clients/ios/README.md`, add to "Refreshing an OPDS source" where to cancel, what stays, the day's wait and that the next read begins at the start; add the button to "How far a refresh is".
- [ ] **Step 6:** In `docs/status.md`, add O1003 and O1005 as open and O1004 as closed. Closed goes from 473 to 474 with O1004 in the list, open from 301 to 303, in the sentence and under "What comes next"; the total that opens the section goes up by three. Recount from the table after a rebase, because other lanes change these numbers.
- [ ] **Step 7:** Run `--filter CancelRefreshTests` and `node scripts/check-comments.mjs`. Expected: PASS. Commit: "Offer to cancel a refresh in Sources and behind Library's button on iOS (closes O1004)".

## Before the PR

The controller asks for a slot and has a subagent run the whole package and `scripts/check-all.sh --local-only`, then a review of the whole branch. Davey hears what the review found before the PR is opened, and is asked before any install on the iPad.
