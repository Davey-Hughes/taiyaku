# iOS refresh that says how far it is: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Library, Sources and the button in the corner say how far each refresh is, a pull's spinner no longer stands in the middle, and a notice matches what the person has.

**Architecture:** The crawl in `OPDSAdapter` reports its stage through a closure and counts the lists of series. `AppEnvironment` keeps one observable progress object for each source that is being read, and the views only show it. `OPDSRefreshRecord` gets optional fields from which the notices choose their words.

**Tech stack:** Swift 6, SwiftUI, Swift Testing and XCTest, SwiftPM package `clients/ios/Packages/TaiyakuKit` (iOS 17, macOS 14 for tests). Paths below are relative to that package unless they start with `clients/` or `docs/`.

**Spec:** `docs/superpowers/specs/2026-12-22-ios-progressive-refresh-design.md`. This is its PR 2: goals 2 and 6 and "The spinner of a pull". Goal 1 (batches) is not part of it.

## Global constraints

- Nothing changes in what a refresh reads, removes, moves or joins, nor in its tries and time limits.
- The text of a line changes at most twice a second, and a new count redraws only the line.
- Numbers in texts are formatted for the locale ("1,127"). Names in notices stand in “ ”.
- New fields of `OPDSRefreshRecord` and its `Problem` are optional: a stored record without them must still decode with its missed volumes.
- UI text says "directory", never "folder". Comments say why, never what the code used to do (`scripts/check-comments.mjs`).
- Tests run one at a time: `swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`. The whole package, a simulator and the gate need a turn from the PR coordinator; single suites do not.
- Before a new test is trusted, the defect it names is applied by hand and the test is seen to fail.
- Subagents delete nothing.

## Review focus

1. A series that two libraries hold, or that another list led to first: the count still reaches its total. (Task 1)
2. A source is edited while it is read: the counts of the old crawl never show in the line of the new one. (Task 2)
3. Two callers share one crawl, and one of them ends first: one line, which keeps its count and its time. (Task 2)
4. An alert comes up while the button's list is open: it is shown after the list has closed, and not lost. (Task 4)
5. The clock was set back, or the record is from the version before: no notice is dropped for good, and none is made up. (Task 5)

---

### Task 1: The crawl says how far it is

**Files:**
- Create: `Sources/OPDSClient/OPDSCrawlProgress.swift`
- Modify: `Sources/OPDSClient/OPDSAdapter.swift` (`buildLibraryIndex`, `crawl`, `crawlNextPages`, `reserveNextChild`, `fetchFeed`, `CrawlTraffic`), `Sources/OPDSClient/OPDSLibraryIndex.swift`
- Test: `Tests/OPDSClientTests/OPDSClientTests.swift`

**Interfaces, produced:**

```swift
public struct OPDSCrawlProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case catalog
        case findingSeries(found: Int)
        /// `library` is nil when the catalog has one library or none.
        case series(read: Int, listed: Int, library: String?)
        case lists(read: Int)
        case lastLists
    }
    public var stage: Stage
    /// From a request to the source's own server without an answer until that server's next answer.
    public var isWaitingForServer: Bool
}
// OPDSAdapter.buildLibraryIndex, new last parameter
reportProgress: @escaping @Sendable (OPDSCrawlProgress) -> Void = { _ in }
// OPDSLibraryIndex
public struct SeriesCount: Sendable, Equatable { public let read: Int; public let listed: Int }
/// Over all libraries. Nil when the crawl found no list of series.
public var seriesCount: SeriesCount?   // init parameter, default nil
```

Decisions:

1. A list is one of series when `list.holdsSeries` is true in `crawl`. While its pages are read, the stage is `findingSeries` with the links found so far. The lists chosen from it (`grandchildren`) are the series: their number is added to `listed` of the library they are in, and each that is read adds one to `read`.
2. A series whose address was visited before counts as read when the crawl passes over it. One that failed, was cut off by a limit or belongs to a server given up on does not. One that a round reads later adds to `read`, and never again to `listed`.
3. `lists(read:)` begins with the tenth list read while no list of series is known; before that the stage is `catalog`. `lastLists` begins with the first list set aside, only if series were counted, and stays to the end.
4. The state is one lock-protected object that `CrawlTraffic` holds, because `fetchFeed` runs six at a time. It reports only when the value differs from the last one. A try that was lost because the app left does not set `isWaitingForServer`, nor does a linked server.

- [ ] **Step 1: Write the failing tests**
  - `testProgressOfACatalogWithoutLibraries`: a list of series with two pages of two. The reported stages, in order and without repeats: `.catalog`, `.findingSeries(found: 2)`, `.findingSeries(found: 4)`, `.series(read: 0, listed: 4, library: nil)` up to `.series(read: 4, listed: 4, library: nil)`. `index.seriesCount == .init(read: 4, listed: 4)`.
  - `testProgressCountsEachLibraryByItself`: Manga with three series and Comics with two, one of them also in Manga (review focus 1). The last stages are `.series(read: 3, listed: 3, library: "Manga")` and `.series(read: 2, listed: 2, library: "Comics")`; `seriesCount == .init(read: 5, listed: 5)`.
  - `testProgressOfASeriesThatIsReadAgain`: one of three series fails for its two tries and then answers. No report has `listed` above 3, and the last has `read: 3`.
  - `testSeriesThatFailAreNotCountedAsRead`: one of three answers 500. `seriesCount == .init(read: 2, listed: 3)` and `gaps.failedFeeds == 1`.
  - `testProgressOfACatalogWithoutAListOfSeries`: 12 lists. No `.lists` before `.lists(read: 10)`; `seriesCount == nil`.
  - `testProgressOfListsSetAside`: a list of series and a list set aside. The last stage is `.lastLists`.
  - `testProgressTellsOfAServerWithoutAnAnswer`: the second series times out once. A report with `isWaitingForServer` and an unchanged stage comes, and the last one has it false. The same for a linked server gives no such report.
- [ ] **Step 2: Run** `--filter OPDSClientTests`; the new tests fail.
- [ ] **Step 3: Implement** by the decisions above.
- [ ] **Step 4: Run** `--filter 'OPDSClientTests|OPDSTimeoutTests|OPDSRefreshTests'`; all pass. Commit.

### Task 2: One line for each source that is being read

**Files:**
- Create: `Sources/AppUI/SourceReadProgress.swift` (the object, its texts, and the view `SourceReadProgressLine`), `Tests/AppUITests/SourceReadProgressTests.swift`
- Modify: `Sources/AppUI/AppRouter.swift` (`activeReads`, `beginRead`, `endRead`, `endWorkOnSource`, `crawlAndStoreCatalog`), `Sources/AppUI/SourcesView.swift` (`SourceRowState`, `sourceRow`), `Sources/AppUI/LibraryView.swift` (`LibraryEmptyState`, `emptyView`)
- Test: also `Tests/AppUITests/FirstReadTests.swift` and `Tests/AppUITests/AppUITests.swift` (`testSourceRowStates` and the tests of `LibraryEmptyState`)

**Interfaces:**
- Consumes: `OPDSCrawlProgress` and `reportProgress` from Task 1.
- Produces:

```swift
@MainActor @Observable final class SourceReadProgress: Identifiable {
    enum Stage: Equatable { case taiyaku, opds(OPDSCrawlProgress), saving }
    nonisolated let id: String          // the source's ID
    let startedAt: Date
    private(set) var stage: Stage
    func text(sourceName: String) -> String
    /// Can be called from anywhere. Keeps the latest and shows it at most every `interval`.
    nonisolated func report(_ progress: OPDSCrawlProgress)
    func noteSaving()
    init(source: Source, startedAt: Date, interval: Duration = .milliseconds(500))
}
// AppEnvironment
/// Every source that is being read, the one that has run longest first.
var readsUnderWay: [(source: Source, progress: SourceReadProgress)] { get }
func readProgress(of source: Source) -> SourceReadProgress?
```

Texts, exactly:

| Stage | Text |
|---|---|
| `.opds`, `.catalog` | Stump: reading the catalog |
| `.findingSeries(found: 340)` | Stump: 340 series found |
| `.series(400, 1127, nil)` | Stump: 400 of 1,127 series |
| `.series(400, 600, "Manga")` | Stump: 400 of 600 series in Manga |
| `.lists(read: 340)` | Stump: 340 lists read |
| `.lastLists` | Stump: reading the last lists |
| any `.opds` with `isWaitingForServer` | the text above, then ", waiting for the server" |
| `.saving` | Stump: saving |
| `.taiyaku` | Home: reading the library |

Decisions:

1. The object is made when a source enters `activeReads` and dropped when it leaves, so a second caller joins it. An edit drops it with the reads from before it. The crawl holds the object that it began with, so what an old crawl reports goes nowhere.
2. The dictionary of objects is observed; it changes only when a source enters or leaves. Only `SourceReadProgressLine` reads `stage`. `sourceRow` therefore puts the line in as a view and `SourceRowState.text` is nil for `.beingRead`.
3. The empty Library keeps its title "Reading “Stump”" and shows the lines of the sources in its scope in place of `message`, which goes for this state.
4. The line has `.accessibilityElement(children: .combine)` and the trait `.updatesFrequently`. The announcement at the end stays the one that `LibraryEmptyState.announcement` makes today.

- [ ] **Step 1: Write the failing tests**
  - `texts`: the table above, with the locale `en_US`.
  - `reportsAreShownAtMostEveryInterval`: with an interval of 200 ms, 1,000 reports from another thread change `stage` at most twice within the first 200 ms, and the last one is shown in the end.
  - `aReadHasALine` for both kinds of source: `readsUnderWay` has the source while it is read, and is empty after. For OPDS the text goes from "reading the catalog" to "0 of 2 series" while the lists of the two series are held.
  - `savingIsShown`: during a save that is held, the stage is `.saving`.
  - `sharedCrawl` (review focus 3): two callers; the first is cancelled or ends. Same object, same `startedAt`.
  - `editDuringARead` (review focus 2): the old crawl reports after the edit; the new line still says "reading the catalog".
  - `longestFirst`: three sources begun at different times, one not in the scope on screen.
  - `aCountDoesNotRedrawTheRows`: `withObservationTracking` over `readsUnderWay` hears nothing of a report.
- [ ] **Step 2: Run** `--filter 'SourceReadProgressTests|FirstReadTests'`; the new tests fail.
- [ ] **Step 3: Implement.** Change the tests of `SourceRowState` and `LibraryEmptyState` that quote the old texts.
- [ ] **Step 4: Run** `--filter 'SourceReadProgressTests|FirstReadTests|OPDSRefreshTests|AppUITests.AppUITests/'`; all pass. Commit.

### Task 3: The spinner of a pull closes in time

**Files:**
- Modify: `Sources/AppUI/ForegroundGate.swift`, `Sources/AppUI/AppRouter.swift` (`refreshCurrentScopeForPull`), `Sources/AppUI/SeriesDetailView.swift` (`.refreshable`), `Sources/AppUI/OPDSCatalogBrowserView.swift` (`.refreshable`)
- Test: `Tests/AppUITests/ForegroundGateTests.swift`, `Tests/AppUITests/OPDSRefreshTests.swift`

**Interfaces, produced:**

```swift
// ForegroundGate
func waitUntilDeparture(orEndOf work: Task<Void, Never>, atMost limit: Duration? = nil) async
// AppEnvironment
internal var longestPull: Duration = .seconds(1)
/// For pages that have no other sign of loading, so it has no limit in time.
func waitForPull(_ work: Task<Void, Never>) async
```

The work goes on after each of the three ends. The two pages keep the `Task` that shields their work from SwiftUI's cancellation, and wait for it through `waitForPull`.

- [ ] **Step 1: Write the failing tests**
  - `limit` in `ForegroundGateTests`: work that never ends and a limit of 20 ms returns, and the work is not cancelled; work that ends first returns before a limit of 60 s.
  - `pullOfASlowSource`, for All and for one source: with `longestPull = .milliseconds(20)` and `/series/b` held, the pull ends, `isRefreshing(source)` stays true, and after the gate opens both series are there.
  - `pullInFront` sets `longestPull = .seconds(60)` and keeps its meaning: a quick refresh ends with its pull.
  - `waitForPull`: ends when the app leaves, and not after `longestPull`.
- [ ] **Step 2: Run** `--filter 'ForegroundGateTests|OPDSRefreshTests'`; the new tests fail.
- [ ] **Step 3: Implement**, and rewrite the comment on `refreshCurrentScopeForPull` to give both reasons for an early end.
- [ ] **Step 4: Run** the same; all pass. Commit.

### Task 4: The corner's spinner is a button with the list

**Files:**
- Create: `Sources/AppUI/LibraryRefreshButton.swift`, `Tests/AppUITests/LibraryRefreshButtonTests.swift`
- Modify: `Sources/AppUI/LibraryView.swift` (the toolbar item with "Refresh Library")

**Interfaces:**
- Consumes: `readsUnderWay` and `SourceReadProgressLine` from Task 2.
- Produces:

```swift
enum LibraryRefreshButtonState: Equatable {
    case refresh(isEnabled: Bool)
    case reading(count: Int)
    init(readCount: Int, isRefreshing: Bool, canRefreshScope: Bool)
    var accessibilityLabel: String { get }
}
struct LibraryRefreshButton: View { let canRefreshScope: Bool }
/// "Since 20:14", with the day unless that is today.
func startText(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String
```

Decisions:

1. `.reading` whenever `readCount > 0`, whichever scope is shown. Otherwise `.refresh`, enabled when nothing refreshes and the scope can be refreshed, as today.
2. The list is a `.popover` with `.presentationCompactAdaptation(.popover)`, so the iPhone shows no sheet. Each entry has the progress line and `startText` under it, in the order of `readsUnderWay`. It scrolls when it is taller than the screen allows.
3. The popover closes by itself when `readsUnderWay` becomes empty. It is registered with `coordinatedChildModal` like the Library's other modals, so an alert waits for it.
4. `startText` shares its date style with `SourceResult.text`; move the style to one place.
5. VoiceOver: "Refresh Library", or "1 source is being read" / "2 sources are being read" with the hint "Shows how far each one is".

- [ ] **Step 1: Write the failing tests**
  - `state`: `(0, false, true)` is `.refresh(isEnabled: true)`; `(0, true, true)` and `(0, false, false)` are `.refresh(isEnabled: false)`; `(2, true, false)` is `.reading(count: 2)`. The three labels of decision 5.
  - `startText`: "Since 20:14" for today and a text with the day for yesterday, in `en_GB`.
  - `alertWaitsForTheList` (review focus 4): with a child modal registered, a message set in `lastErrorMessage` leaves `canPresentRootAlert` false, and true once it is unregistered.
- [ ] **Step 2: Run** `--filter LibraryRefreshButtonTests`; it fails.
- [ ] **Step 3: Implement**, and build the app for a simulator (needs a turn).
- [ ] **Step 4: Run** the filter again; it passes. Commit.

### Task 5: Notices that match what the person has

**Files:**
- Modify: `Sources/AppUI/OPDSRefresh.swift` (`OPDSRefreshRecord`, `Problem`, `SourceRefreshNotice`), `Sources/AppUI/AppRouter.swift` (`crawlAndStoreCatalog`, `refreshNotices`, `refreshProblem`), `Sources/AppUI/LibraryView.swift` (the `onChange` that announces), `Sources/AppUI/SourcesView.swift` (`SourceRowState.idle` gets `remark: String?`)
- Test: `Tests/AppUITests/OPDSRefreshTests.swift`

**Interfaces:**
- Consumes: `OPDSLibraryIndex.seriesCount` from Task 1.
- Produces:

```swift
// OPDSRefreshRecord.Problem, all optional
let isFirstRead: Bool?        // no refresh of the source has missed nothing yet
let hasSeries: Bool?          // whether the library had series of the source when this was noted
let seriesCount: Count?       // set only when every list that failed was the list of one series
// OPDSRefreshRecord, all optional
private(set) var lastGoodAt: Date?
private(set) var lateInARow: Int?
private(set) var lastTryGotNoAnswer: Bool?
/// What the row in Sources says besides a problem.
var remark: String? { get }
mutating func note(_ index: OPDSLibraryIndex, isFirstRead: Bool, startedAt: Date, wasAskedFor: Bool)
mutating func note(_ error: any Error, feedCount: Int?, isFirstRead: Bool, hasSeries: Bool, startedAt: Date, wasAskedFor: Bool)
// AppEnvironment
/// The first of `notices` that VoiceOver has not said yet, or that a person has asked for again since.
func noticeToAnnounce(of notices: [SourceRefreshNotice]) -> SourceRefreshNotice?
```

Texts, each followed by the reason:

| Kind | First read | Series here | Title | Text |
|---|---|---|---|---|
| failed | yes | no | “Stump” could not be read | Nothing was added. The app tries again by itself. |
| failed | yes | yes | “Stump” could not be refreshed | The library shown is not complete yet. |
| failed | no | any | “Stump” could not be refreshed | The library shown may be out of date. |
| partial, lists failed | yes | any | “Stump” is not complete yet | 1,114 of 1,127 series are here. The app tries again by itself. |
| the same without a count | yes | any | “Stump” is not complete yet | Some series are missing. The app tries again by itself. |
| partial, no list failed | yes | any | “Stump” was read only in part | (the reason alone) |
| partial with a count | no | any | “Stump” was refreshed only in part | 13 of 1,127 series could not be read and may be out of date. |
| partial without one | no | any | “Stump” was refreshed only in part | The library shown may be out of date. |

Decisions:

1. A source is on its first read when it has no record and no series, or while its record says so, until `gaps.hidesNothing`. A record without the fields counts as one of a later refresh.
2. With a count, the reason leaves out "13 lists could not be read." and keeps why. The count is set only when `gaps.failedFeeds == listed - read`.
3. An automatic try that ends with `OPDSCrawlGaps.isLostConnection` before the catalog was read leaves `problem` as it is and sets `lastTryGotNoAnswer`. If there is no problem, it becomes `failed` when `lastGoodAt` is missing, in the future, or a day old or more. A record without `lastGoodAt` takes `crawledAt` for it if it has no problem. Any other end clears `lastTryGotNoAnswer`.
4. `lateInARow` counts refreshes with `hidesNothing` and `readOutOfTurn`; any other refresh that read the catalog sets it to 0.
5. `remark` is "The last try got no answer.", or else from three late ones on "The server answered some lists late each time, so books that it no longer has may still be shown."
6. `refreshNotices(for:)` leaves out a source that is being read. `wasAskedFor` lets VoiceOver say a notice again.

- [ ] **Step 1: Write the failing tests**
  - `noticeTexts`: every row of the table, with the reason "The request timed out."
  - `firstReadInPart`: 3 series, one answers 500: "“Komga” is not complete yet", "2 of 3 series are here. The app tries again by itself. The server answered with error 500." A second refresh with the same fault says the same; a good one clears it; the next with that fault says "1 of 3 series could not be read and may be out of date."
  - `automaticTryWithoutAnAnswer`: after a good refresh 23 hours old no notice, and the remark; after 24 hours the notice; after a partial one its text stays; asked for by hand the notice at once; an automatic 401 the notice at once.
  - `recordFromTheVersionBefore` (review focus 5): a stored JSON with an open partial problem and missed volumes decodes, keeps today's text, and its missed volumes still go at the next complete refresh. `lastGoodAt` in the future with an automatic try without an answer gives the notice.
  - `lateThreeTimes`: two late refreshes give no remark, the third does, a complete one takes it away. Library has no notice throughout.
  - `noticeWhileItsSourceIsReadAgain`: gone while the list is held, back after the same fault. `noticeToAnnounce` is nil when that refresh ran by itself, and the notice when a person asked.
  - Change the tests that quote the old texts for a source that was never read.
- [ ] **Step 2: Run** `--filter OPDSRefreshTests`; the new tests fail.
- [ ] **Step 3: Implement** by the decisions above. `remark` is shown under the row's result in the secondary colour.
- [ ] **Step 4: Run** `--filter 'OPDSRefreshTests|FirstReadTests|OPDSSourceMoveTests|AppUITests.AppUITests/'`; all pass. Commit.

### Task 6: A Taiyaku source that the return reads again raises no alert

**Files:**
- Modify: `Sources/AppUI/AppRouter.swift` (`runRefreshAllSources`, `refreshTogether`, `refreshSingleSourceForGroup`, `tryToRefresh`, `refreshSourceReportingError`, `heldBackFailures`, `refreshSourceInternal`)
- Test: `Tests/AppUITests/FirstReadTests.swift`

**Interfaces, produced** (private): `tryToRefresh` and its callers return `SourceOutcome { succeeded: Bool; message: String?; wasLostInAnAbsence: Bool }` in place of the pair.

Decisions:

1. A failure of a Taiyaku source is held back when `isLostConnection` is true and the app has left since the read began, whether or not the source is new. `tellHeldBackFailures` stays the only place that decides when it is told.
2. It is not held back when a later read of the source was saved meanwhile. The marker tells this only for new sources, so count the saved reads of each source and compare with the number from the start.
3. In a refresh of all, other failures are told as today. One that is held back does not take the place of another's message.

- [ ] **Step 1: Write the failing tests**
  - `pullOnAllLosesATaiyakuSourceThatTheReturnReads`: a source read before; its request is lost in an absence longer than the minute; the return reads it. `lastErrorMessage` stays nil.
  - `...ThatTheReturnFailsToRead`: told once, after the return's read has failed.
  - `...WithinTheMinute`: the return does not read it, so it is told on the return.
  - `pullOnTheSource`: the same three for a refresh of the source alone.
  - `laterReadWasSavedFirst`: the read of the return ends well before the lost one reports. Nothing is told.
  - Change `taiyakuFailureIsTold`: its third case (left, read before, lost connection) is now told only after a return that does not read the source. The other two stay as they are.
- [ ] **Step 2: Run** `--filter FirstReadTests`; the new tests fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter 'FirstReadTests|OPDSRefreshTests'`; all pass. Commit.

### Task 7: Docs, and a try on the simulators

**Files:**
- Modify: `clients/ios/README.md` ("Refreshing an OPDS source"), `docs/status.md` (the row of O967), the spec (a section "Changed while PR 2 was built")

- [ ] **Step 1: README.** New: the lines and what they count, the button and its list, the end of a pull's spinner on the three pages, the late server's remark. Changed: the bullets on notices, on the row in Sources and on the pull's spinner after an absence.
- [ ] **Step 2: O967** stays open: move what is done out of "What remains" and leave PR 3. The counts of open items do not change.
- [ ] **Step 3: Spec.** Add what the plan settled beyond it: the tenth list, the three texts of Task 5 that its table does not have, and anything that changed since.
- [ ] **Step 4: Ask the coordinator for a turn**, then on the two `refresh-tryout` simulators with the made-up servers in `title-fault/rig/` beside the handoff, with a list of 300 series:
  - a pull of a slow source: the spinner is gone after a second, and list and large title are back in their places, 6 of 6, on iPhone and iPad;
  - the list behind the button with two sources, one of them ending while it is open, on iPhone (a popover, not a sheet) and iPad, in light and dark and at the largest text size;
  - a series' page and the OPDS browser: pull, leave, return; no spinner stands still;
  - an alert that comes while the list is open.
- [ ] **Step 5: Run the whole package and the gate** `scripts/check-all.sh --local-only` in the coordinator's turn, output to a log in the scratch directory. Quote its closing line. Commit.

After Task 7: review of the whole branch, report to Davey, then a try on the iPad with `scripts/try-app.mjs` once Davey agrees. The PR title: "Say how far an iOS refresh is, and what the library has". It does not close O967.
