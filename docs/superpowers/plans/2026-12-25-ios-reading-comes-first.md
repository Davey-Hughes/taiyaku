# iOS: reading comes first: implementation plan

**Status: not built.** Davey dropped it on 2026-12-26 after Task 1. In the app's own code, against a made-up server with the times of a real Komga over 5 Mbit/s and 100 ms, a refresh made a 1 MB page load 17.8% longer (1.80 to 2.12 s, 95% interval 14.3% to 22.0%). That is within the 20% of step 5, and at a turn every ten seconds no page after the first was late, because the reader loads three ahead. The time of 0.5 s for each list in Task 1 was wrong: a list took 307 ms at six at once. `loadTaiyakuBook` in Task 4 is `loadTaiyakuBookForReader`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Pages, books being opened and downloads come before the refresh of an OPDS source.

**Architecture:** The crawl gets its own session pool. A new `ReadingLoads` knows which pages and books are loading, and the crawl asks it before each request. While a reader is open or a download runs, the crawl has one request under way instead of six.

**Tech stack:** Swift 6, SwiftUI, Swift Testing, package `clients/ios/Packages/TaiyakuKit`. Paths are relative to it unless they start with `clients/` or `docs/`.

**Spec:** `docs/superpowers/specs/2026-12-25-ios-quick-refresh-design.md`, part 1. One PR.

## Before the first task

1. O1004 has merged, and `ios-quick-refresh` is rebased on `origin/main`. Check the names below against the merged code.
2. The PR coordinator has given an O-number, and a slot for each heavy run.

## Choices the spec left open

- **30 seconds count for each load, from its start.** While pages keep loading without a gap of a second, the crawl waits. A large book that is still loading after 30 seconds no longer stops the crawl, but its open reader keeps it at one request.
- **Filmstrip thumbnails and page matching do not hold the crawl back**, like covers. The small requests that open a book do.
- **"One request" is per source.** Two sources read at once have one each, so a server that hangs does not stop the other.
- **Behind a cookie gate** the first cover, page or download after a refresh signs in for itself. Downloads already do that today when the app has no cookie yet.

## Global constraints

- Values: hold ends 1 second after the last load, or 30 seconds after a load began; 1 request instead of 6; text after 5 seconds.
- Exact text at the end of the line: `, waiting while you read`
- Waiting uses up no tries and no time limits, and does not count as the app having left.
- Requests under way finish. Local files never count as loading.
- Changes in `AppRouter.swift` stay small. Comments say why, not what the code used to do. Say "directory".
- Tests: `swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`. Each new test is seen to fail with its defect put in by hand.
- Subagents delete nothing, push nothing and install nothing on a device.

## Review focus

1. The app leaves while a request is held back: nothing is sent while it is away, and no try is used up. (Task 3)
2. Cancel Refresh while requests are held or wait for their turn: the read ends at once. (Task 3)
3. A request fails while only one is allowed: the next one still gets its turn. (Task 3)
4. A page load is cancelled by a quick turn: it stops counting. (Task 3)
5. A source behind a cookie gate: covers, pages and downloads still work after a refresh. (Task 2)

---

### Task 1: Measure before

**Files** (none in the repository), in `~/.local/state/agents/taiyaku/ios-partial-refresh/reading-first/`: `slow-link.mjs`, `ReadingProbeTests.swift`, `results.md`.

- [ ] **Step 1:** Write `slow-link.mjs`: a made-up OPDS server behind a relay on 127.0.0.1. All connections share 5 Mbit/s, and a round trip takes 100 ms. It serves 2,341 series lists, each after 0.5 s (Davey's Komga: 192 s, six at once), and pages of 1 MB. Take the size of a list from one real list.
- [ ] **Step 2:** Check it with `curl`: 1 MB alone takes 1.6 to 2.0 s, and two at once about twice that.
- [ ] **Step 3:** Write the probe. Copy it into `Tests/AppUITests/` only to run it, and never commit it. It opens a comic with `openReader`, turns a page every ten seconds for 20 pages, and loads each page and the next three through `makePageProvider`, two at a time. It notes each time, and how many lists the refresh reads per minute.
- [ ] **Step 4:** Run it three times without a refresh and three times with one. Write median, slowest and lists per minute to `results.md`.
- [ ] **Step 5:** If the median with a refresh is already within 20%, stop and tell Davey before building anything.

### Task 2: A session pool for the crawl

**Files:** `Sources/AppUI/AppRouter.swift` (`crawlAndStoreCatalog`, `saveSource`, `deleteSource`); tests in `Tests/AppUITests/CredentialScopeTests.swift`.

**Produces:** `@ObservationIgnored let crawlSessions = AuthenticatedSessionPool()` on `AppEnvironment`.

- [ ] **Step 1:** Change the OPDS cookie gate test that has the steps "Refresh crawls the catalog" and "Cold download". After the refresh, `crawlSessions.hasCookies` is true and `AuthenticatedSessionPool.shared.hasCookies` is false. The cover then gets its own cookie; page, EPUB and download reuse that one.
- [ ] **Step 2:** Add `crawlCookiesEndWithTheSource`: after an edit of the password, and after a delete, `crawlSessions.hasCookies` is false.
- [ ] **Step 3:** Run `--filter CredentialScopeTests`. Expected: it does not compile.
- [ ] **Step 4:** Pass `crawlSessions` to `makeOPDSAdapter` in `crawlAndStoreCatalog` only. Invalidate it at both places that invalidate `.shared`.
- [ ] **Step 5:** Run `CredentialScopeTests`, `SourceEditTests` and `AppUITests`. Expected: PASS. Commit.

### Task 3: The crawl gives way

**Files:** create `Sources/OPDSClient/ReadingLoads.swift` and `Tests/OPDSClientTests/ReadingLoadsTests.swift`; modify `Sources/OPDSClient/OPDSAdapter.swift` (`buildLibraryIndex`, `CrawlTraffic`, `fetchFeed`), `Sources/OPDSClient/OPDSCrawlProgress.swift`, `Tests/OPDSClientTests/OPDSClientTests.swift`.

**Produces:**

```swift
public final class ReadingLoads: Sendable {
    public init(quiet: Duration = .seconds(1), longest: Duration = .seconds(30), noticeAfter: Duration = .seconds(5))
    public func during<T>(isolation: isolated (any Actor)? = #isolation, _ load: () async throws -> T) async rethrows -> T
    func begin(at: ContinuousClock.Instant) -> UUID
    func end(_ load: UUID, at: ContinuousClock.Instant)
    /// Nil when a request can be sent.
    func holdEnd(at now: ContinuousClock.Instant) -> ContinuousClock.Instant?
}
// buildLibraryIndex, after awaitForeground:
readingLoads: ReadingLoads? = nil, isNarrow: @escaping @Sendable () async -> Bool = { false }
// OPDSCrawlProgress, with a default in init:
public var isWaitingWhileReading: Bool = false
```

`holdEnd` is the latest of (last end + `quiet`) and (start + `longest`) of each load under way, if that is still to come.

`admitRequest` repeats this until nothing makes it wait. Whatever waits starts again at 1, because the app can leave meanwhile:

1. Ask `isNarrow`: the limit is 1 or `maxCrawlConcurrency`.
2. Wait for the app, and keep its departures.
3. Wait for a pause the server asked for.
4. If `holdEnd` is set, sleep until then, but 100 ms at most, because a load can end sooner.
5. If the limit is reached, wait until a request finishes. This one is woken, as in `ForegroundGate.waitForChange`: a poll would add its step to thousands of lists.

Then, with no `await` in between, it checks the server's request limit and takes its place. `fetchFeed` gives the place back as soon as `requestFeed` returns or throws, so not during the pause before another try, and never when `admitRequest` threw.

- [ ] **Step 1:** Write `ReadingLoadsTests` with made-up instants from `t`:
  - nothing loading: `holdEnd(at: t) == nil`
  - begun at `t`: at `t + 29 s` it is `t + 30 s`; at `t + 30 s` it is nil
  - two loads, one ended at `t + 2 s`: still `t + 30 s`; the other ended at `t + 3 s`: `t + 4 s`, and nil at `t + 4 s`
  - `during` that throws or is cancelled: ended
- [ ] **Step 2:** Write the crawl tests beside `testACrawlWaitsForTheAppAndThenReadsAllItsLists`, with `catalog(ofSeries: 40)`, short durations, and `readingLoads` and `isNarrow` as new parameters of the `crawl` helper:
  - `testNoRequestIsSentWhileAPageLoads`: a load begins during the first six; they finish, and none follows until it ends. Then all 40 volumes, `isComplete`, one try for each list.
  - `testALoadThatHangsHoldsTheCrawlOnlySoLong`: `longest` 200 ms, a load that never ends: the crawl completes.
  - `testOneRequestAtOnceWhileNarrow`: most at once is 1. When `isNarrow` turns false it is 6 again. When it turns true while six are held, they go out one by one.
  - `testAFailedRequestGivesItsPlaceBack`: narrow, with `.noAnswer` once and `.status(500)` once: the crawl ends.
  - `testTheAppLeavesWhileARequestIsHeld`: nothing is sent before `comeBack()`, and one try for each list.
  - `testCancellationEndsTheHold`, for a hold and for a wait for a place: `CancellationError`, and nothing more is sent.
  - `testTheProgressTellsOfALongHold`: `noticeAfter` 50 ms: `isWaitingWhileReading` is reported once the hold has lasted that long, and false after the next request goes out. Never for a shorter hold, and never for waiting for a place.
- [ ] **Step 3:** Run `--filter OPDSClientTests`. Expected: it does not compile.
- [ ] **Step 4:** Implement. Run it again. Expected: PASS, also the two old tests that expect six at once. Commit.

### Task 4: The app says what is loading

**Files:** create `Sources/AppUI/CountedPageProvider.swift` and `Tests/AppUITests/ReadingComesFirstTests.swift`; modify `Sources/AppUI/AppRouter.swift`, `Tests/AppUITests/AppUITests.swift` (two checks of the provider's type).

**Produces:** `struct CountedPageProvider: PageProvider { let base: any PageProvider; let loads: ReadingLoads }`, and `@ObservationIgnored var readingLoads = ReadingLoads()` on `AppEnvironment`, which tests replace.

- `CountedPageProvider` counts `pageData`, `originalPageData` and `pageDimensions`. It hands `thumbnailData`, `smallPageData`, `pageCount` and `fittedLongEdge` to `base` uncounted, and not to the protocol's defaults.
- `during` goes around the network request only, never around a cache hit, in: `openOPDSPublication` and `hydrateOPDSManifest` (manifest), `loadTaiyakuBook`, `loadTaiyakuBookImage`, `resolveLocalEPUBFile` (inside the shared download's operation), `prepareTaiyakuReader` (detail and positions).
- `makePageProvider` wraps both remote providers, and `openOPDSPublication` wraps the one it makes. Archives on the device stay as they are.
- `crawlAndStoreCatalog` passes `readingLoads`, and as `isNarrow`: `activeReaderSession != nil || !downloadManager.activeIDs.isEmpty`, asked on the main actor.

- [ ] **Step 1:** Write the tests with `OPDSLibrary` and `CatalogServer.hold`:
  - `aPageHoldsTheRefresh`, for an OPDS and for a Taiyaku page: while the page is held, no new list is asked for; after it, the refresh ends with every series.
  - `aBookBeingOpenedHoldsTheRefresh`: the same with `resolveLocalEPUBFile`.
  - `coversAndThumbnailsDoNot`: with one of each held, the refresh ends.
  - `anOpenReaderLeavesOneRequest` and `aDownloadLeavesOneRequest`: at most one list at once; six again after the reader closes or the download ends.
- [ ] **Step 2:** Run `--filter ReadingComesFirstTests`. Expected: FAIL.
- [ ] **Step 3:** Implement, and let the two type checks look at `base`.
- [ ] **Step 4:** Run it with `OPDSRefreshTests`, `FirstReadTests`, `CancelRefreshTests`, `OPDSOpenCancellationTests`, `EPUBCacheTests` and `AppUITests`. Expected: PASS. Commit.

### Task 5: The line says why it waits

**Files:** `Sources/AppUI/SourceReadProgress.swift` (`text(of:locale:)`), `Tests/AppUITests/SourceReadProgressTests.swift`.

- [ ] **Step 1:** Extend `texts`: with `isWaitingWhileReading` each line ends with `, waiting while you read`, also when `isWaitingForServer` is true, because the app is not asking the server then.
- [ ] **Step 2:** Run `--filter SourceReadProgressTests`: FAIL. Implement: PASS. Commit.

### Task 6: Measure after, and the docs

**Files:** `clients/ios/README.md`, `docs/status.md`, `docs/notes.md`.

- [ ] **Step 1:** Run the probe as in Task 1. **Done when** the median page is within 20% of its time without a refresh, and the refresh still reads lists in every minute. If not, stop and bring the figures to Davey.
- [ ] **Step 2:** `README.md`: what gives way to what, in "Refreshing an OPDS source"; the new text, in "How far a refresh is"; the crawl's own cookies, in "Sign-in details and linked files".
- [ ] **Step 3:** `notes.md`: a section with the set-up and the figures before and after. `status.md`: the row for this PR's O-number, and the counts.
- [ ] **Step 4:** Run the whole package, then `scripts/check-all.sh --local-only`, and quote its closing line. Commit.
- [ ] **Step 5:** Ask Davey before installing the branch with `scripts/try-app.mjs`. Then, by hand on the real Komga or Stump: read a streamed comic during a refresh, open an EPUB, and start a download.
- [ ] **Step 6:** Review the whole branch diff, tell Davey what it found, and only then open the PR.

## How to build it

Subagent-driven, as Davey chose on 2026-12-25: Task 3 changes the code that every refresh passes through, and a mistake there can stop a refresh for good, so each task gets a fresh review.
