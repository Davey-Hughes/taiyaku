# Page matching across editions, iOS: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In the iOS reader's Single layout when switching editions, and in Compare Editions, draw the other edition's page at the scale and place of the read page's art, measured on the device ahead of time and kept there.

**Architecture:** A pure Swift matcher, held to the web's contract, measures one pair of pages at a time off the main thread, from the decoded page when the reader holds it and a 512 px rendition otherwise. Results live in a bounded in-memory cache backed by a GRDB table, keyed by member file and page. `MangaPageCell` draws a page with a correction as its image view's transform, inside the zooming container; `MangaReaderViewController` names the anchor, waits briefly on a flip, and schedules measuring once the reader rests. The controller is given its measurer from outside: without one it draws and fetches exactly what it does today, which is also what the setting's "off" does.

**Tech Stack:** Swift 6, UIKit, Accelerate, GRDB 7, SwiftUI for the setting, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-21-page-matching-design.md`, with its measurements in `docs/notes.md`, "Page matching across editions: measurements and a prototype (2026-12-21)". Read both before any task. The web side is built (`web/src/pageMatch/`) and is the reference wherever this plan says "as the web's".

## Global Constraints

- Layouts: Single when switching editions, and Compare Editions. In 2-Page Spread and Vertical Scroll nothing is measured, nothing is corrected and no flip waits. What counts is the effective `layoutMode`, so Compare falling back to Single on a narrow screen behaves as Single.
- The read page is drawn exactly as today and never moves. After a flip in Single, the anchor is the page read before the flip, until the next page turn; flipping on to a third edition keeps that anchor, and flipping back to the anchor's own page draws it plain. In Compare Editions the anchor is the active pane's page and the page moved is the companion.
- The measurement is the design's table, exactly as `web/src/pageMatch/matcher.ts` has it: grey at 480 px high; landscape at aspect 1 or more, then blank below a deviation of 20; a score of at least 0.45 is a match; B to A is `s' = 1/s`, `dx' = -dx/s`, `dy' = -dy/s`. `matcherVersion = 1`.
- The correction: `k = s * hA / hB` and a move of `(-dx * hA, -dy * hA)`, where `hA` and `hB` are the heights each page's art takes aspect-fitted in the box. In Single the scale is about the art's centre. In Compare it is about the seam edge and the sideways shift is left out. The corrected page is clipped to its own pane.
- A matched pair draws its own correction. A weak, blank or unmeasured pair draws the typical correction of its pair of files, or none. A landscape page on either side, a page in its edition's `spreads`, and a page whose counterpart is a gap or unaligned draw none and are never measured.
- The typical correction, per pair of member files: the median `s` of its matched pages, and `dx` and `dy` the medians over matched pages whose read page has the same parity within its file. The median of an even count is the upper middle value.
- A page on screen is never redrawn with a new correction. It is chosen when the page is presented and kept as a measurement, not in points, so a new size recomputes it.
- Waiting: only a flip in Single waits, up to 500 ms (`waitCap`), and not when the last page or edition change was less than 350 ms before (`rapidPress`). A page turn never waits. The Compare companion never waits.
- Ahead of time: 150 ms (`rest`) after the reader stops at a place and once that place shows its page, measure the place, the two after it and the one before, against `companionEdition`. One pair at a time, at utility priority. A new place replaces the queue.
- The cache is on the device only: at most 32 pairs of files, the least recently used dropped first, and 400 pages each. A database error never fails the reader; the session carries on from memory.
- Matching needs a Taiyaku work's detail (`TaiyakuWorkDetail`), which holds each member's `sha256` and the alignment. Local imports and OPDS volumes are drawn as today.
- The setting: `ReaderPreferences.pageMatching`, on by default, on for saved preferences without the key, a toggle "Page Matching" under Reader Defaults. It is not synced.
- Deployment target iOS 17.0. UIKit code stays behind `#if canImport(UIKit)` so `swift test` runs on macOS. Only Task 1's clock and bench measure time, inside `#if DEBUG`; nothing of them is in a Release build.
- Contract and test pages are generated, never published pages.
- Text: "directory", never "folder". Comments say why, never history or measurements, and cite the design by path (`node scripts/check-comments.mjs` before each commit). Commit messages are plain sentences with no prefix and no attribution lines. Nothing committed names a machine path, a host, a device or signing ID, or a scan source.
- Every new test is checked by hand-mutation (AGENTS.md): apply the defect it names, watch it fail, revert.
- Implementers delete nothing. List what can go in the report.

## Review Focus

1. **The iPad rotated, or its window resized, with a lined-up page on screen.** It stays lined up at the new size. Tests: Task 4, `aLinedUpPageStaysLinedUpWhenItsCellIsResized`; Task 6, `aLinedUpPageStaysLinedUpAfterTheWindowIsResized`.
2. **Turning on after a flip, then turning back.** Once the next page has been shown, the page the flip showed lined up has left the screen. It is now simply read, so it comes back plain, even when the collection view kept its cell. Test: Task 6, `aPageTurnedBackToAfterAFlipIsPlain`. Turned straight back to while the next page is still loading, it has not left the screen, since the turn cover shows it, and it keeps its correction. So does a companion in Compare Editions, lined up or plain. Tests: `aPageTurnedStraightBackToFromOneStillLoadingIsStillLinedUp`, `aCompanionTurnedStraightBackToStaysAsItIs`.
3. **Offline.** Two downloaded editions are measured from their archives. With only one downloaded, the reader shows no new error and keeps measuring nothing. Tests: Task 5, `aDownloadedPageIsMeasuredFromItsArchive`; Task 7, `aCompanionThatIsNotAvailableIsNotMeasured`.
4. **The reader closed or the app left while a pair is being measured.** Nothing more is fetched, and nothing on screen changes when the result lands. Measuring starts again when the app comes back. Tests: Task 7, `closingTheReaderStopsMeasuring`, `leavingTheAppStopsMeasuringUntilTheReturn`.
5. **The database refusing a read or write.** Flips still line up from this session's measurements. Test: Task 3, `aStoreThatThrowsLeavesTheSessionsMeasurements`.

---

## File Structure

Paths are under `clients/ios/Packages/TaiyakuKit/`.

| File | Holds |
| --- | --- |
| `Sources/CoreModels/PageMatch.swift` (new) | `PageRef`, `PageMatchPair`, `PageMatchFiles`, `PageMeasurement`, `PageFit`, `PageMatch` (thresholds, limits, version), `PageMatchStoring` |
| `Sources/ReaderEngine/PageMatch/PageGray.swift` (new) | `PageGray`, resampling, grey from a `CGImage` |
| `Sources/ReaderEngine/PageMatch/PageMatcher.swift` (new) | the search, `measure(_:_:)` |
| `Sources/ReaderEngine/PageMatch/PageMatchCache.swift` (new) | this session's measurements, the typical correction, writes to the store |
| `Sources/ReaderEngine/PageMatch/PageMeasurer.swift` (new) | one job at a time, the queue ahead, waiting on one pair |
| `Sources/ReaderEngine/PageMatch/PageCorrection.swift` (new) | the geometry: fit and box to transform |
| `Sources/ReaderEngine/PaintClock.swift`, `PaintBench.swift` (new, `#if DEBUG`) | press-to-paint times and the scripted run |
| `Sources/Storage/PageMatchStore.swift` (new) | the GRDB side of `PageMatchStoring` |
| `Sources/Storage/DatabaseManager.swift` | migration `v19_page_matches`, after `v18_server_place` |
| `Sources/ArchiveReader/PageProvider.swift`, `Sources/TaiyakuAPI/TaiyakuClient.swift:1475` | `smallPageData(at:)` |
| `Sources/TaiyakuAPI/TaiyakuDTOs.swift` | `TaiyakuSidecarEdition.pageRef(forPage:)` beside `memberPage(forSlot:)` (`:442`) |
| `Sources/ReaderEngine/MangaPageCell.swift` | panes that can clip, corrected drawing |
| `Sources/ReaderEngine/MangaReaderViewController.swift` | anchor, flip wait, companion correction, schedule |
| `Sources/ReaderEngine/MangaReaderView.swift`, `Sources/AppUI/AppRouter.swift`, `Sources/AppUI/SettingsView.swift`, `Sources/CoreModels/ReaderPreferences.swift` | the setting and the wiring |

Commands, from the repository root:

- macOS tests: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`
- UIKit tests, from `clients/ios/Packages/TaiyakuKit`: `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -parallel-testing-enabled NO -derivedDataPath <scratch>/dd -only-testing:ReaderEngineTests/<suite> CODE_SIGNING_ALLOWED=NO`

`swift test` compiles none of the UIKit code, so a task that touches it is not done until its suites pass in the simulator.

---

### Task 1: Press to paint, and today's times on the iPad

**Files:**
- Create: `Sources/ReaderEngine/PaintClock.swift`, `Sources/ReaderEngine/PaintBench.swift`, `Tests/ReaderEngineTests/PaintClockTests.swift`
- Modify: `Sources/ReaderEngine/MangaReaderViewController.swift` (start the bench from `fireFirstContentReadyOnce`, `:2131`), `docs/notes.md`

**Interfaces:**
- Produces, all inside `#if DEBUG && canImport(UIKit)`:
  ```swift
  @MainActor final class PaintClock {
      /// Milliseconds from the call to the first display-link tick at which isPainted holds, as that
      /// tick's targetTimestamp; nil after limit.
      func time(limit: Duration = .seconds(10), press: () -> Void, isPainted: @escaping () -> Bool) async -> Double?
  }
  @MainActor final class PaintBench {
      static var isRequested: Bool   // the environment has TAIYAKU_PAINT_BENCH
      init(controller: MangaReaderViewController)
      func run() async
  }
  extension MangaReaderViewController {
      /// The current slot's cell shows every page it has, in this edition, with no turn cover over it.
      func hasPainted(editionKey: String, page: Int) -> Bool
  }
  ```
- Task 8 reruns `PaintBench` with matching off and on.

- [ ] **Step 1: Write the failing tests** in `PaintClockTests` (simulator), on the `Reader` harness (`MangaReaderHarness.swift`):
  - `aHeldPageIsNotPaintedUntilItLoads`: page 1 held; `hasPainted(editionKey: "raw", page: 1)` is false after `step(.forward)`, true once released and shown.
  - `aPageUnderTheTurnCoverIsNotPainted`: while `controller.turnCover != nil`, `hasPainted` is false for the page turned to.
  - `theClockGivesUpAtItsLimit`: `time(limit: .milliseconds(100), press: {}, isPainted: { false })` is nil.
- [ ] **Step 2: Run them, watch them fail** to compile.
- [ ] **Step 3: Implement the clock.** A `CADisplayLink` started before `press()`, at `preferredFrameRateRange` 120, stopped on the first tick that finds `isPainted()`. The start is `CACurrentMediaTime()` just before `press()`.
- [ ] **Step 4: Implement the bench.** It sets `instantPageTurns = true`, then per layout (Single, then Compare Editions through `setLayoutMode`) runs two rounds. Each round clears the decoded pages (`PagePrefetchCache.clearAll`), so that its first flips are first flips, and starts from page 40: 8 times, settle 1.5 s, then in Single `switchEdition` to the other edition (first flip), back, there again (repeat flip), back, settle, one `stepForward` (page turn); then settle and 12 `stepForward`, each pressed as soon as the last has painted (fast page turning); then in Single one flip (flip after fast turning). Compare runs the turns and the fast turning only. It prints one line per press: `paint {"layout":…,"round":…,"action":…,"page":…,"ms":…}`, and `paint done` at the end. It runs once per opened volume, only when `isRequested`.
- [ ] **Step 5: Run the tests,** then `swift test` for the package. Expected: PASS.
- [ ] **Step 6: Check nothing ships.** Build the Release configuration for the simulator and run `nm` on the app binary: no `PaintClock` or `PaintBench` symbol.
- [ ] **Step 7: Commit:** "Time press to paint in debug builds of the iOS reader".
- [ ] **Step 8: Measure today's times on the iPad (controller, with the owner).** Build this commit for the device as an optimised Debug build under its own bundle ID, so the owner's installed app and its library are not touched: `-configuration Debug SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule ENABLE_TESTABILITY=NO`. Serve copies of the four prototype volumes from this Mac to the local network. Launch with `xcrun devicectl device process launch --console --environment-variables '{"TAIYAKU_PAINT_BENCH":"1"}'`; the owner opens each volume once, landscape. Keep the raw lines outside the repository.
- [ ] **Step 9: Record** typical, 90th percentile and worst per action and layout in `docs/notes.md`, as a bullet "Today's times on the iPad" in the page matching section, with what a press and a paint are here and the network used. Commit: "Record the iOS reader's press-to-paint times on an iPad".

Tasks 2 to 5 change nothing the bench measures, so they may start while Step 8 waits for the iPad. Task 6 may not start before Step 9.

### Task 2: The matcher, held to the shared contract

**Files:**
- Create: `Sources/CoreModels/PageMatch.swift`, `Sources/ReaderEngine/PageMatch/PageGray.swift`, `Sources/ReaderEngine/PageMatch/PageMatcher.swift`, `Tests/ReaderEngineTests/PageMatcherTests.swift`, `Tests/ReaderEngineTests/PageScenes.swift` (the contract's rasteriser, as `web/tests/support/pageScenes.ts`)
- Modify: `docs/contracts/README.md` (the `page-match.json` row gains iOS `ReaderEngineTests` (`PageMatcherTests.swift`))

**Interfaces:**
- Produces, in CoreModels:
  ```swift
  public struct PageRef: Sendable, Hashable { public let sha256: String; public let page: Int }
  /// a is the read page, b the page drawn to line up with it.
  public struct PageMatchPair: Sendable, Hashable { public let a: PageRef; public let b: PageRef }
  public enum PageMeasurement: Sendable, Equatable {
      case matched(score: Double, s: Double, dx: Double, dy: Double, aspectA: Double, aspectB: Double)
      case weak(score: Double, aspectA: Double, aspectB: Double)
      case blank(aspectA: Double, aspectB: Double)
      case landscape(aspectA: Double, aspectB: Double)
      public var inverted: PageMeasurement { get }
  }
  public enum PageMatch {
      public static let matcherVersion = 1
      public static let matchScore = 0.45, blankDeviation = 20.0, landscapeAspect = 1.0, grayHeight = 480
      public static let filePairLimit = 32, pagesPerFilePair = 400
  }
  ```
  and in ReaderEngine:
  ```swift
  struct PageGray: Sendable { let width: Int; let height: Int; var data: [Float]
      func resized(width: Int, height: Int) -> PageGray
      init?(_ image: CGImage)   // 480 px high, 8-bit device grey, medium interpolation
  }
  enum PageMatcher { static func measure(_ a: PageGray, _ b: PageGray) -> PageMeasurement }
  ```

- [ ] **Step 1: Write the failing tests** in `PageMatcherTests` (macOS):
  - `thresholdsMatchTheContract`: the four thresholds equal the JSON's.
  - `recoversTheContractsPairs`, one argument per case: `expect.kind` matches, and for `matched` `s`, `dx` and `dy` are within the file's `tolerance`.
  - `theInverseOfAPairIsThePairTheOtherWay`: "b printed smaller and lower" inverted is within tolerance of "the same pair the other way".
  - `aBlankReadPageIsBlank`: a blank `a` against the `panels` scene is `.blank`.
  - `greyFromAnImageMeasuresTheSame`: a scene drawn at 960 px high into a `CGImage`, through `PageGray(_:)`, against the same scene's grey measures `s` within 0.004 of 1.
  Give the suite `.timeLimit(.minutes(5))`: each case is a full search in an unoptimised build.
- [ ] **Step 2: Run, watch it fail** to compile.
- [ ] **Step 3: Implement** by porting `matcher.ts` function by function, with vDSP for the inner loops as the handoff's `prototype/bench/main.swift` has them. Round as JavaScript does, `(x + 0.5).rounded(.down)`, so both clients pick the same pixel positions.
- [ ] **Step 4: Run** `swift test … --filter PageMatcherTests`. Expected: PASS, every contract case.
- [ ] **Step 5: Commit:** "Measure how two editions' pages line up, in Swift".

### Task 3: Keeping measurements

**Files:**
- Create: `Sources/Storage/PageMatchStore.swift`, `Sources/ReaderEngine/PageMatch/PageMatchCache.swift`, `Tests/StorageTests/PageMatchStoreTests.swift`, `Tests/ReaderEngineTests/PageMatchCacheTests.swift`
- Modify: `Sources/CoreModels/PageMatch.swift`, `Sources/Storage/DatabaseManager.swift`

**Interfaces:**
- Consumes: Task 2's CoreModels types.
- Produces, in CoreModels:
  ```swift
  /// Two member files whichever way round, low hash first.
  public struct PageMatchFiles: Sendable, Hashable { public let low: String; public let high: String; public init(_ pair: PageMatchPair) }
  public struct PageFit: Sendable, Equatable { public let s: Double, dx: Double, dy: Double; public let aspectA: Double? }
  public protocol PageMatchStoring: Sendable {
      /// Oriented low to high. Marks the files as used.
      func measurements(for files: PageMatchFiles) throws -> [PageMatchPair: PageMeasurement]
      func save(_ measurement: PageMeasurement, for pair: PageMatchPair) throws
  }
  ```
  in Storage, `public struct PageMatchStore: PageMatchStoring { public init(database: DatabaseManager) }`, and in ReaderEngine:
  ```swift
  @MainActor public final class PageMatchCache {
      public init(store: (any PageMatchStoring)?)
      func load(_ files: PageMatchFiles) async            // once per files and session, off the main thread
      func measurement(for pair: PageMatchPair) -> PageMeasurement?   // oriented a to b
      func put(_ measurement: PageMeasurement, for pair: PageMatchPair)  // memory now, store in the background
      func fit(for pair: PageMatchPair) -> PageFit?       // own, else typical, none for landscape
  }
  ```
- A pair of one file is ordered by page, as `cache.ts`'s `aIsLow`.

- [ ] **Step 1: Write the failing store tests:** `roundTripsEveryKind`; `answersEitherDirectionFromOneRow`; `dropsTheLeastRecentlyUsedFilesPastTheLimit` (33 pairs of files, the first re-read before the 33rd: the second is gone, the first stays); `keepsTheNewest400PagesOfAPair`; `measurementsFromAnotherMatcherVersionAreNotRead` (a row written with version 0 through SQL).
- [ ] **Step 2: Write the failing cache tests:** `ownMeasurementWins`; `aWeakPairDrawsTheTypicalCorrection` with matched `s` of 1.02, 1.04, 1.06, 1.08 giving 1.06, and `dx` taken only from read pages of the same parity; `aLandscapePairDrawsNothing`; `theTypicalCorrectionReadTheOtherWayIsInverted`; `aStoreThatThrowsLeavesTheSessionsMeasurements` (a store whose every call throws: `put` then `fit` still answers).
- [ ] **Step 3: Run both, watch them fail.**
- [ ] **Step 4: Add the migration** `v19_page_matches`.

  | Table | Columns |
  | --- | --- |
  | `page_match_files` | `lowSHA256`, `highSHA256` (primary key together), `matcherVersion`, `usedAt` |
  | `page_matches` | `lowSHA256`, `highSHA256` (reference the row above, cascade on delete), `lowPage`, `highPage` (primary key: all four), `kind`, `score`, `s`, `dx`, `dy`, `aspectLow`, `aspectHigh`, `measuredAt` |

  Saving under a new `matcherVersion` drops that pair's old rows first. Evict in the same transaction as the save.
- [ ] **Step 5: Implement the store and the cache.** The cache never touches the database on the main thread: a long catalog write would hold a flip.
- [ ] **Step 6: Run** `--filter 'PageMatchStoreTests|PageMatchCacheTests|StorageTests'`. Expected: PASS.
- [ ] **Step 7: Commit:** "Keep page measurements on the device".

### Task 4: Drawing a page lined up

**Files:**
- Create: `Sources/ReaderEngine/PageMatch/PageCorrection.swift`, `Tests/ReaderEngineTests/PageCorrectionTests.swift` (macOS), `Tests/ReaderEngineTests/MangaPageMatchCellTests.swift` (simulator)
- Modify: `Sources/ReaderEngine/MangaPageCell.swift` (`:466` hierarchy, `:517` reuse, `:560` configure, `:608` Contents, `:710` `imageFrame`, `:835` `setImage`, `:978` `layoutImageViews`)

**Interfaces:**
- Consumes: `PageFit`.
- Produces:
  ```swift
  struct PageCorrection: Equatable, Sendable {
      let fit: PageFit
      let anchorAspect: Double
      enum Hug { case centre, leftEdge, rightEdge }   // the edge of the art that stays put
      /// About the view's centre; nil for a landscape page on either side or an empty box.
      func transform(box: CGSize, drawnAspect: Double, hug: Hug) -> CGAffineTransform?
  }
  // MangaPageCell
  func configure(…, unreliablePages: Set<Int> = [], corrections: [MangaPageSide: PageCorrection] = [:]) -> UUID
  func setImage(_ image: UIImage, forSide side: MangaPageSide, token: UUID, correction: PageCorrection? = nil)
  func setCorrection(_ correction: PageCorrection?, forSide side: MangaPageSide)   // for a cell not on screen
  func correction(forSide side: MangaPageSide) -> PageCorrection?
  func artFrame(forSide side: MangaPageSide) -> CGRect?   // painted art, in the container's coordinates
  ```

- [ ] **Step 1: Write the failing geometry tests:**
  - `flippingScalesAboutTheCentre`: box 1032 by 1376, anchor aspect 0.8, drawn 0.75, fit `s` 1.02, `dx` 0.01, `dy` -0.005: `a` and `d` 0.95625, `tx` -12.9, `ty` 6.45.
  - `comparingKeepsTheSeam`: box 688 by 1032, anchor 0.7, drawn 0.64, `s` 1, `dx` 0.02, `dy` 0.01: `a` 0.952381, `ty` -9.82857, `tx` 15.7257 with `.rightEdge` and -15.7257 with `.leftEdge`.
  - `aLandscapePageOnEitherSideIsNotMoved`: nil for an anchor or drawn aspect of 1.
- [ ] **Step 2: Write the failing cell tests:**
  - `aCorrectedSinglePageIsPaintedAtTheAnchorsHeight`: cell 300 by 400, image 225 by 300, anchor aspect 0.8, `s` 1, `dx` 0.02: `artFrame(.left)` is (1.875, 12.5, 281.25, 375).
  - `aLinedUpPageStaysLinedUpWhenItsCellIsResized`: the same cell taken to 400 by 300 gives the frame a new cell of that size gives.
  - `aCompanionStaysAtTheSeamAndInItsPane`, for RTL and LTR: with `k` above 1 the companion's seam edge is at half the width, its pane clips, and the active side's `artFrame` equals an uncorrected cell's.
  - `withoutACorrectionNothingIsClippedOrMoved`: single, pair and compare give the image frames they give today, with identity transforms and panes that do not clip.
  - `aReusedCellForgetsItsCorrection`; `theTurnCoverKeepsTheCorrection` (`contents` shown by a second cell gives the same `artFrame`).
- [ ] **Step 3: Run both, watch them fail.**
- [ ] **Step 4: Implement.** Each image view goes in a pane view that fills its half (or the whole cell in Single) and has `clipsToBounds` on only while its page has a correction, so every other page is drawn as today, spine included. Set the image view's transform to identity before its frame and the correction after it, since a frame under a transform is undefined. The single image view already fills the box around the art's centre, so it needs no fitted rect. `imageFrame(forSide:)` answers in the container's coordinates, as now.
- [ ] **Step 5: Run** both new suites and `MangaCompareSlotCellTests`, `MangaPageLoadingTests`, `SpreadLayoutTests` in the simulator. Expected: PASS.
- [ ] **Step 6: Commit:** "Let a page cell draw a page lined up with another".

### Task 5: Measuring one pair at a time

**Files:**
- Create: `Sources/ReaderEngine/PageMatch/PageMeasurer.swift`, `Tests/ReaderEngineTests/PageMeasurerTests.swift`, `Tests/TaiyakuAPITests/PageRefTests.swift`
- Modify: `Sources/ArchiveReader/PageProvider.swift`, `Sources/TaiyakuAPI/TaiyakuClient.swift`, `Sources/TaiyakuAPI/TaiyakuDTOs.swift`

**Interfaces:**
- Consumes: `PageMatchCache`, `PageMatcher`, `PageGray`.
- Produces:
  ```swift
  // PageProvider: a rendition to measure, 512 px on the long edge where the source can give one.
  func smallPageData(at index: Int) async throws -> Data   // default: pageData(at:)
  // TaiyakuSidecarEdition: nil out of range or for a page in spreads.
  public func pageRef(forPage page: Int) -> PageRef?

  public struct PageMatchJob: Sendable {
      let pair: PageMatchPair
      let a: PageSource; let b: PageSource
      struct PageSource: Sendable { let pageIndex: Int; let provider: any PageProvider; let decoded: @Sendable () -> CGImage? }
  }
  @MainActor public final class PageMeasurer {
      public let cache: PageMatchCache
      public convenience init(cache: PageMatchCache)
      init(cache: PageMatchCache, measure: @escaping @Sendable (PageMatchJob) async throws -> PageMeasurement)
      func ahead(_ jobs: [PageMatchJob])                    // replaces the jobs not yet started; [] stops
      func ensure(_ job: PageMatchJob, upTo cap: Duration) async   // before any queued job; returns when kept, failed, or at the cap
  }
  ```

- [ ] **Step 1: Write the failing tests.** `PageMeasurerTests` with an injected, held `measure`: `measuresOnePairAtATime`; `aNewPlaceReplacesTheQueue`; `ensureGoesBeforeTheQueue`; `ensureReturnsAtItsCap` (held forever, cap 50 ms, returns, and the result is still kept when it lands); `aPairAlreadyKeptIsNotMeasuredAgain`, in either direction and from the store; `aFailedPairIsNotTriedAgainThisSession`. With the real `measure`: `aDecodedPageIsNotFetched` (the provider records no request); `aDownloadedPageIsMeasuredFromItsArchive` (two generated archives through `CBZArchiveReader`, matched). `PageRefTests`: a page in the second member gives that member's hash and local index; a page in `spreads` and one past the end give nil; `smallPageData` of `TaiyakuRemotePageProvider` requests `?w=512`.
- [ ] **Step 2: Run, watch them fail.**
- [ ] **Step 3: Implement,** with the queue rules of `web/src/pageMatch/measurer.ts`. Load the files' stored measurements (`cache.load`) before deciding a pair is unmeasured. Fetch, decode and match in a detached utility task, so a waiting flip raises its priority and nothing runs on the main actor. A small rendition never enters `PagePrefetchCache`, whose memory is for pages shown.
- [ ] **Step 4: Run** both suites. Expected: PASS.
- [ ] **Step 5: Commit:** "Measure page pairs in the background on iOS".

### Task 6: The setting, and lining up a flip

**Files:**
- Create: `Tests/ReaderEngineTests/MangaPageMatchFlipTests.swift` (simulator)
- Modify: `Sources/CoreModels/ReaderPreferences.swift`, `Sources/AppUI/SettingsView.swift:53`, `Sources/AppUI/AppRouter.swift` (`:1042` and `:1596` beside `readerLayoutStore`, `:11343` the reader), `Sources/ReaderEngine/MangaReaderView.swift` (`:277`, `:618`), `Sources/ReaderEngine/MangaReaderViewController.swift` (`:403` init, `:1265` `switchEdition`, `:1447` `commitEditionSwap`, `:2714` `showPages`, `:3323` `willDisplay`), `Tests/CoreModelsTests/CoreModelsTests.swift`

**Interfaces:**
- Consumes: `PageMeasurer`, `PageCorrection`, `pageRef(forPage:)`, `EditionMapper.correspondence`.
- Produces: `ReaderPreferences.pageMatching: Bool` (default true); `MangaReaderViewController.init(…, pageMeasurer: PageMeasurer? = nil)` and `var pageMeasurer: PageMeasurer?`; `MangaReaderView.init(…, pageMeasurer: PageMeasurer? = nil)`; `AppEnvironment.pageMeasurer`, one for the app, passed to a reader only while `preferences.pageMatching` is on. In the controller, for Task 7:
  ```swift
  struct PagePlace: Equatable { let editionKey: String; let page: Int }
  /// nil unless both are whole pages of one Taiyaku work, aligned with each other.
  func matchJob(anchor: PagePlace, shown: PagePlace) -> PageMatchJob?
  func correction(anchor: PagePlace, shown: PagePlace) -> PageCorrection?
  ```

- [ ] **Step 1: Write the failing tests.** Preferences: `pageMatchingIsOnUnlessTurnedOff` (default, a payload without the key, a round trip of false). Flips, on `CompareReaderFixture` in Single with a work detail and a measurer whose `measure` the test holds or answers:
  - `aFlippedPageIsDrawnLinedUp` and `theReadPageIsPlainBeforeAndAfterFlippingBack`
  - `aThirdEditionLinesUpWithThePageReadBeforeTheFlips`
  - `aTurnAfterAFlipDrawsPlainPages` and `aPageTurnedBackToAfterAFlipIsPlain`
  - `aFlipWaitsForItsMeasurement`: held, the outgoing page stays; answered, the page appears lined up
  - `aFlipDoesNotWaitPastTheCap`: held for good, the page appears with the typical correction, and does not change when the measurement lands
  - `aFlipRightAfterATurnDoesNotWait`
  - `aPageTurnedToWhileAFlipWaitsIsKept` (the loop at `:1311` maps the new page)
  - `aGapASpreadAndAWidePageAreDrawnAsToday` and `doubleSpreadAndVerticalNeitherWaitNorCorrect`
  - `aLinedUpPageStaysLinedUpAfterTheWindowIsResized`
  - `withoutAMeasurerAFlipIsAsToday`: no correction, and the provider's request log equals today's
- [ ] **Step 2: Run, watch them fail.**
- [ ] **Step 3: Implement the setting and the wiring.** Settings toggle `Page Matching` after Instant Page Turns; add to the footer: "Page matching draws the other edition's page at the size and place of the page you are reading, when you switch editions in Single Page or compare them."
- [ ] **Step 4: Implement the flip.** Keep `flipAnchor: PagePlace?`, set at `commitEditionSwap` to the page read before the first flip, cleared when `currentPageIndex` changes by a turn, a jump or a reconciled position, and on a layout change. The wait goes in `switchEdition`'s loop after `decodeSwapTarget` and before `waitForScrollingToEnd`, so a reader who moves meanwhile is still followed. Rapid is judged at the press, from the last change of page or edition. `anchorAspect` is the recorded `pageAspectRatios` value, else the fit's `aspectA`, else there is no correction. `willDisplay` sets each cell's correction for its present role, which is what makes a kept cell plain again. Making providers can open an archive, so keep one per edition for measuring until `updateConfiguration` replaces the factory.
- [ ] **Step 5: Run** the new suite, `MangaEditionSwitchTests`, `MangaReaderTurnTests`, `MangaCompareEngineControllerTests` and `ReaderOnScreenTests` in the simulator, and `swift test` for the package. Expected: PASS.
- [ ] **Step 6: Commit:** "Line up the other edition's page after a switch on iOS".

### Task 7: Compare Editions, and measuring ahead

**Files:**
- Create: `Tests/ReaderEngineTests/MangaPageMatchCompareTests.swift`, `Tests/ReaderEngineTests/MangaPageMatchAheadTests.swift` (simulator)
- Modify: `Sources/ReaderEngine/MangaReaderViewController.swift` (`:1053` `cancelAllWork`, `:2205` `prefetchAroundCurrentPage`, `:2900` `showComparePages`, `:3075` `retryCompareSide`), `clients/ios/README.md`

**Interfaces:**
- Consumes: `matchJob`, `correction`, `PageMeasurer.ahead`.

- [ ] **Step 1: Write the failing compare tests:** `theCompanionIsLinedUpAndTheActivePageIsPlain`, for RTL and LTR; `aCompanionThatLoadsLaterIsLinedUpAsItAppears`; `theCompanionNeverWaits` (measurement held: both pages appear, the companion plain, and it stays so when the measurement lands); `aCellFilledAheadTakesAMeasurementMadeBeforeItIsShown`; `swappingEditionsLinesUpTheNewCompanion`.
- [ ] **Step 2: Write the failing schedule tests:** `measuresThePlaceTheTwoAfterAndTheOneBefore` (in that order, against `companionEdition`); `turningQuicklyMeasuresOnlyWhereItStops`; `nothingIsMeasuredUntilThePlaceShowsItsPage` (page held); `doubleSpreadAndVerticalMeasureNothing`; `aCompanionThatIsNotAvailableIsNotMeasured`; `closingTheReaderStopsMeasuring`.
- [ ] **Step 3: Run, watch them fail.**
- [ ] **Step 4: Implement.** The schedule hangs on `prefetchAroundCurrentPage`, which every change of place already calls: cancel the last rest, wait 150 ms, wait until `cellOfCurrentSlot` shows something, then `ahead`. The companion's correction is chosen where its image is set, in `showComparePages` and in `retryCompareSide`.
- [ ] **Step 5: Run** both suites, then every `ReaderEngineTests` and `ReaderOnScreenTests` suite in the simulator, comparing any failure with main by name. Expected: no failure main does not have.
- [ ] **Step 6: Document it** in `clients/ios/README.md`, a section "Lining up two editions" after "Compare editions (Manga)": what is lined up and in which layouts, that the app fetches small copies of the other edition's pages while you read, that measurements stay on the device, that it needs a Taiyaku server's alignment, and the setting.
- [ ] **Step 7: Commit:** "Line up Compare Editions and measure ahead on iOS".

### Task 8: The iPad check, records and the gate

**Files:**
- Modify: `docs/notes.md`, `docs/status.md` (what is built, for iOS; O954 stays open), `Sources/ReaderEngine/PaintBench.swift`

- [ ] **Step 1: Let the bench take rounds with matching off and on in turn** (off, on, off, on), by setting `pageMeasurer` to nil, or to a new one over an empty cache with no store, so that every on round measures its pairs again. Add 10 cold first flips each way: a page not measured yet, flipped as soon as it is drawn.
- [ ] **Step 2: Measure on the iPad (controller, with the owner),** set up as in Task 1 Step 8.
- [ ] **Step 3: Judge.** For every action, on's typical and 90th percentile lie within the range of off's two rounds widened by 4 ms, half a frame at 120 Hz. The cold first flip is reported, not judged. If an action fails, stop and ask the owner. `waitCap` and `rapidPress` change only on these figures.
- [ ] **Step 4: The owner looks** at the four volumes on the iPad: flips in portrait, Compare Editions in landscape, a rotation with a lined-up page on screen.
- [ ] **Step 5: Record** the figures and the owner's verdict in `docs/notes.md`, and correct its "Not measured" bullet. Update `docs/status.md`.
- [ ] **Step 6: Run** `scripts/check-all.sh --local-only` into a log file, and quote its closing line. Run `swift test` for the whole package.
- [ ] **Step 7: Commit:** "Record the iOS page matching checks".
- [ ] **Step 8: Whole-branch review,** every finding fixed, then the handoff's pull request steps.
