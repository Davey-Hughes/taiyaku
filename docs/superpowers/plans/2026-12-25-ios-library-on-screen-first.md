# iOS: the library on screen first: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development, with one implementer and one reviewer for each task, then a review of the whole branch. Steps use checkbox (`- [ ]`) syntax for tracking.

PR 2 of the spec, O1010. Approved by Davey on 2026-12-25, with both decisions below.

**Goal:** a refresh of an OPDS source reads the library that is chosen in Library first, and ends with the same result as today.

**Spec:** `docs/superpowers/specs/2026-12-25-ios-quick-refresh-design.md`, part 2. Paths are under `clients/ios/Packages/TaiyakuKit`. Written against main at `23a0e6bee` (#601).

**How:** the crawl asks the app for a library ID each time it is about to begin a library. If one was read out of catalog order, the crawl goes through the libraries a second time in catalog order, from the answers that it kept, so names, books and libraries come out as they would have without the choice.

## Decided

1. **A new source shows only the libraries that already have series in the app.** So in its first read you could hardly ever choose one that is still to come. The first batch therefore saves the names of all libraries of the source; one that is not read yet is empty until its turn (Task 3).
2. **"On screen" is what is chosen in Library,** also while a book, Sources or Settings is open. With All Libraries, the whole source or a search of all libraries, the order is today's.

## Rules for every task

- With no library chosen, requests, progress and result are exactly today's. The existing tests stay as they are.
- A library that has begun is read to its end. Reading one early never sets `gaps.readOutOfTurn`.
- Same result means the same series, names, covers, books, libraries and gaps, in the same order. Exceptions: a catalog beyond the crawl's limits, where the chosen library is now among what was read, and a server that fails on the way. Neither removes a book, as today.
- Each new test is seen failing with its defect put in by hand. Tests: `swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`. The controller asks the PR coordination session before each build or test run.
- Subagents delete, push and install nothing.

## Task 1: The crawl takes the wanted library first

Files: `Sources/OPDSClient/OPDSAdapter.swift`, `Tests/OPDSClientTests/OPDSClientTests.swift`.

Produces: a last parameter of `buildLibraryIndex`, `libraryToReadFirst: @escaping @Sendable () async -> String? = { nil }`, which returns an `OPDSLibrary.id`.

- [ ] Give the test helper `crawl` the same parameter, and add `summary(of: OPDSLibraryIndex)`: everything named under "Same result", with `feedCount` and `seriesCount`, without dates.
- [ ] Write the failing tests, on `twoLibraries` (Manga, then Comics, with one series in both):
  - `testWantedLibraryIsReadFirst`: with Comics wanted, `finished` is Shared, Three, One, Two.
  - `testLibraryIsAskedForBeforeEachOne`: of three libraries, the third is wanted only once the first has begun; the order is first, third, second. Wanting none again goes on with the first one unread.
  - `testOrderOfLibrariesDoesNotChangeTheResult`: equal summaries for either library first, in these catalogs: a series with one address in both libraries, under another title and cover in each; a book in two series lists; libraries with books only; lists that are set aside; a list below a selection.
  - `testUnknownLibraryChangesNothing`: an ID that the server no longer has gives today's requests and result.
  - `testWantedLibraryWithoutAnswerIsReadAgain`: its first list fails once; all is read, and `gaps == readLate`.
  - `testWantedLibraryIsReadWithinTheLimit`: with a small `maxFeeds`, its series are in the index and `reachedLimit` is true.
- [ ] Choose the order in `crawl`, only for the call with `discovered.targets`: before each library, ask, take the first unread target with that `activeLibraryID`, or else the first unread one. `LevelRequests.list(at:)` asks for the chosen list before the others. All targets stay reserved from the start.
- [ ] Settle the order by going through the libraries again. At the first library read out of catalog order, keep a copy of `CrawlState`, and from then on the answer to each list and page, also a failure. After the last library, before `readUnansweredAgain`, run the same `crawl` from that copy in catalog order, with the kept answers in place of requests. Nothing is kept, and nothing runs twice, if no library is read early.
- [ ] The second pass is silent: no progress, no series handed over, no question about the library. Requests counted, limits, failures in a row and what the handover knows carry over from the first pass. It asks only for a list that the first pass did not come to, within the limits.
- [ ] Run `--filter OPDSClientTests`, then commit: "Read a wanted library first in an OPDS crawl on iOS".

## Task 2: The app names the library on screen

Files: `Sources/AppUI/AppRouter.swift` (`crawlAndStoreCatalog`), new `Tests/AppUITests/LibraryOnScreenFirstTests.swift`; `listTwoLibraries` and `rowsOfTheCrawl` in `FirstReadTests.swift` become internal.

Produces: `func libraryToReadFirst(ofSourceID: String) -> String?` in `AppEnvironment`: the ID when `displayedLibraryScope` is `.opdsLibrary` of this source, otherwise nil. The crawl gets it through a weak reference to the environment.

- [ ] Write the failing tests, which read the order from `server.requests`:
  - `chosenLibraryFirst`: for a refresh that was asked for and for an automatic one.
  - `changeDuringARefresh`: Comics is chosen while a list of the first library is held; that library is finished, and Comics comes next.
  - `otherScopes`: All Libraries, the source, a library of another source, and a search of all libraries give today's order.
  - `removesAfterTwoReads`: with Comics first, a book that the server dropped goes after the second complete refresh, and `lateInARow` is 0.
  - `sameRows`: every row is as after a refresh in today's order, also when a cancelled first read is taken up again with batches.
- [ ] Implement it, run `--filter LibraryOnScreenFirstTests`, `OPDSRefreshTests`, `FirstReadTests` and `CancelRefreshTests`, then commit: "Refresh the OPDS library on screen first on iOS".

## Task 3: A first read shows all libraries at once (decision 1)

Files: `Sources/OPDSClient/OPDSFinishedSeries.swift`, `OPDSAdapter.swift` (`handOverOpenSeries`), `Sources/AppUI/FirstReadBatches.swift`; tests in `LibraryOnScreenFirstTests.swift`.

Produces: `OPDSFinishedSeries.sourceLibraries: [OPDSLibrary]`, all that the crawl discovered, in server order. `libraries` keeps its meaning. The batch passes `sourceLibraries` as `libraries` to `addFirstReadBatch`, and the memberships stay as they are.

- [ ] Write the failing tests:
  - `librariesOfAFirstRead`: after the first batch the app has Manga and Comics; Comics, chosen then, is empty, shows the line of the read, and is read next.
  - `cancelledWithAnEmptyLibrary`: after a cancel Comics stays, empty, and the next read fills it.
- [ ] Implement it, run `--filter FirstRead` and `StorageTests`, then commit: "Show every library of an OPDS source from its first batch on iOS".

## Task 4: Docs, review and a try

- [ ] `clients/ios/README.md`, "Refreshing an OPDS source": the order, what counts as chosen, and the libraries of a first read. `docs/status.md`: a closed row O1010 (the total goes up by one, the open counts stay) and, in O1003's row, that this part is done. PR 1's measurement waits for PR 3's notes.
- [ ] The whole Swift package, an app build for the simulator, the comment guard, the short gate, and a names check on head and PR text. Then a review of the whole branch diff, whose findings Davey gets before the PR is opened.
- [ ] With Davey's yes: Taiyaku Blue or Teal on the iPad through `scripts/try-app.mjs`, against a real Komga or Stump. Choose the last library and refresh; its name comes first in the line behind the button.
- [ ] PR title: "Refresh the OPDS library on screen first on iOS (closes O1010)".

## Most likely to go wrong

1. A series that two libraries share changes its name or cover with the order (Task 1, the test of the result).
2. A book is removed, or never removed, because of the order (Task 2, `removesAfterTwoReads`).
3. The chosen library is gone from the server or gives no answer (Task 1).
4. Another library is chosen several times during one refresh: nothing is read twice or left out (Task 1, `testLibraryIsAskedForBeforeEachOne`, which also counts requests).
5. The source is edited or deleted during a refresh: the crawl ends as today and does not keep the environment alive (Task 2, a case in `changeDuringARefresh`).
