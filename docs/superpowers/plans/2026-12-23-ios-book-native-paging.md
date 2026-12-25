# iOS /book Reader: The Scroll View Pages a Paged Book Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In paged layout the web view's own scroll view turns the pages of the iOS `/book` reader, the reader keeps WebKit's own moves out, and the hand-built swipe is gone.

**Architecture:** One pure type, `BookPagedRest`, decides where a paged book may rest and what to do about a scroll view that is somewhere else; the controller's scroll view delegate asks it. Taps keep `showPage` with its cover. A committed touch probe sends real touches, because staged ones passed twice on faults a hand then found.

**Tech Stack:** Swift 6, UIKit, WKWebView, Swift Testing (`ReaderEngineTests` on macOS, `ReaderOnScreenTests` on a simulator), XCUITest and XcodeGen for the probe.

**Spec:** `docs/superpowers/specs/2026-12-23-ios-book-native-paging-design.md`. Read it first; this plan does not repeat its reasons.

## Global Constraints

- Paths without a directory are under `clients/ios/Packages/TaiyakuKit`. "The controller" is `Sources/ReaderEngine/TaiyakuBookReaderViewController.swift`; "the generator" is `TaiyakuBookHTMLGenerator.swift` beside it; "the on-screen tests" are `Tests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests.swift`. Find a function by name: line numbers move with the rebase.
- The spike is the local branch `spike-ios-native-paging`. Read it with `git diff ios-ebook-turns spike-ios-native-paging`; copy behaviour from it, never its `SPIKE` comments, its `TurnLog`, or its `jsMs` and `selected` fields.
- Values from the spec, used as written: half a point (a page's place), 15% of the width (a page caught in flight), a tenth of the width or 0.35 points a millisecond (a pull past an end), 80 ms (the resize flush, unchanged).
- Only public UIKit and WebKit API in `Sources`. Scroll layout, `BookReaderViewController` and the comic reader do not change.
- No test opens `UserDefaults(suiteName:)`, `UserDefaults()` or `UserDefaults.standard`.
- Comments say why, in the present tense; `scripts/check-comments.mjs` fails history markers. Say "directory".
- macOS tests: `swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`.
- On-screen tests, from the package directory, one simulator run at a time: `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=<simulator>' -parallel-testing-enabled NO -only-testing:ReaderOnScreenTests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests CODE_SIGNING_ALLOWED=NO`. The suite is nested: one level less runs nothing and passes. Send the output to a log file outside the working tree and read its summary lines.
- Each new test is seen to fail on the defect it names before it is trusted (docs/ci.md, "Hand-mutation, and the two ways it lies"). Each task's report lists the mutations tried.
- Another open branch, `ios-reader-chrome`, changes `applyPreferences` (its `styleChanged` part) and `resolvedViewportMetrics` in the controller. Leave both functions as they are.
- Commit after each task with a plain-sentence message. Nothing is pushed and nothing goes onto a device without Davey's yes.

## Review Focus

1. **A vertical book under a real finger.** Forward is a swipe to the right, and the next-page tap zone is on the left. Pinned in Task 1 (the probe's vertical steps).
2. **A book of one page.** A pull either way asks for the next or the previous volume and the book never sticks off its place. Pinned in Task 2 (pure) and Task 4 (on screen).
3. **A relayout that starts while a tap's turn is still sliding.** The book ends at a page's place with its block kept. Pinned in Task 5.
4. **Paged to scroll layout and back.** Scroll layout scrolls freely with nothing put back and no recogniser switched off; paged layout pages again. Pinned in Task 5 and Task 6.
5. **A drag that ends before the document is ready, or while an edition is being swapped.** Nothing is reported and the page does not change. Pinned in Task 4.

---

### Task 1: The touch probe, in the repository, with a baseline

**Files:**
- Create: `clients/ios/TouchProbe/project.yml`, `clients/ios/TouchProbe/Sources/main.swift`, `clients/ios/TouchProbe/UITests/TouchTests.swift`, `clients/ios/TouchProbe/UITests/ProbeTouches.h`, `clients/ios/TouchProbe/UITests/ProbeTouches.m`
- Modify: `.gitignore` (beside `clients/ios/*.xcodeproj`), `clients/ios/README.md` (new section after "Timing page turns in the comic reader")

**Interfaces:**
- Consumes: the probe's sources in the lane's state directory (the handoff names it), `scratch/spike-native/touch-probe`: `Sources`, `UITests`, `project.yml`. Copy those five files only.
- Produces: `TouchTests.testHorizontalBook()` and `TouchTests.testVerticalBook()`, run by `cd clients/ios/TouchProbe && xcodegen generate && xcodebuild test -project TouchProbe.xcodeproj -scheme TouchProbe -destination 'platform=iOS Simulator,name=<an iPad simulator>' -derivedDataPath <build directory>`. Later tasks run this command and name steps by the strings below.

- [ ] **Step 1: Rebase and take the baseline of the package.** `git fetch origin && git rebase origin/main` on `ios-ebook-turns`, then run `ReaderEngineTests` on macOS and the on-screen tests. Expected: both pass. A failure here is reported before anything is changed.
- [ ] **Step 2: Copy the probe in.** `project.yml`'s package path becomes `../Packages/TaiyakuKit`. Add `clients/ios/TouchProbe/*.xcodeproj` to `.gitignore`. `scripts/ci-changes.mjs` needs no rule: `^clients/ios/` covers the directory and no CI job builds it.
- [ ] **Step 3: Make it a test.** Every step still runs; a failure is collected and `XCTFail` is called once at the end with all of them. A required step fails when the pages turned differ from the pages expected, or when the app says the scroll view rests more than half a point from a page's place after the step's settle time (the app has to publish that; today it only writes `STUCK` and `rest after` lines). If `XCPointerEventPath` or the event record class cannot be found, the test fails with a message that names the class.
- [ ] **Step 4: Sort the steps.** Required in `testHorizontalBook`, by the probe's names: "8 taps on the right", "3 taps on the left", "3 swipes forward", "2 swipes back", "4 times a swipe forward and a tap at once", both "6 taps that slide 14 points" steps, "6 taps that flick 25 points" left, down and up, the slants of 13 and 24 degrees, the three "still taps" paced steps (250, 350 and 600 ms), and both "12 edge taps 145 ms apart" steps. Printed and never failing: every `rapid` step, the paced steps that slide 6 points, "flick 25 points right", and the slant of 37 degrees. Add one printed step, "double tap on a word": `doubleTap()` on a word in a column, then print whether `app.menuItems["Copy"]` appears within 2 s.
- [ ] **Step 5: Add the vertical book.** The generated book gains a Japanese edition with `pageProgressionDirection: "rtl"`, opened when `PROBE_EDITION=ja`. `testVerticalBook` requires: 6 paced taps 350 ms apart on the left (expect 6 pages forward), 3 taps on the right (expect 3 back), 3 swipes from 0.2 to 0.65 of the width (expect 3 forward), 2 swipes from 0.8 to 0.35 (expect 2 back).
- [ ] **Step 6: Trim.** The probe's hook on `setContentOffset(_:animated:)` and `PROBE_NO_DOUBLE_TAP` were for finding the cause; keep a diagnostic only if a failing step's message uses it.
- [ ] **Step 7: Run it on the reader as it is, and write the result down.** The hand-built swipe is still in place, so this is the baseline. Report each required step's result and the "double tap on a word" line; do not fix the reader here. The "Copy" result is the baseline for the spec's check 7.
- [ ] **Step 8: README.** A section "Testing the /book reader with real touches": what the probe is, the command, the two tests, which steps are required and which only printed, that it runs locally and uses XCUIAutomation's undeclared event classes for its paced taps.
- [ ] **Step 9: Commit.** "Add a probe that sends real touches to the iOS /book reader".

### Task 2: `BookPagedRest`, the pure rule

**Files:**
- Create: `Sources/ReaderEngine/BookPagedRest.swift`
- Test: `Tests/ReaderEngineTests/BookPagedRestTests.swift`

**Interfaces:**
- Consumes: `BookChapterBoundaryDetector.contentOffsetX(forPage:viewportWidth:contentWidth:pageCount:isRTL:)` and `pageIndex(forOffsetX:viewportWidth:contentWidth:pageCount:isRTL:)`, which stay the one pair for a page's offset and an offset's page.
- Produces:

```swift
public enum BookPagedRest {
    public enum Action: Sendable, Equatable {
        case leave
        case putBack(toX: Double)
        case stop(atX: Double)
    }
    public static let placeTolerance: Double = 0.5
    public static let caughtShare: Double = 0.15
    public static let endPullShare: Double = 0.1
    /// Points a millisecond, as `scrollViewWillEndDragging` gives a velocity.
    public static let endFlickSpeed: Double = 0.35

    /// The nearest of the places a paging scroll view rests at: each whole width from the left that
    /// lies within the content, and the content's end.
    public static func nearestPlace(toOffsetX offsetX: Double, viewportWidth: Double, contentWidth: Double) -> Double
    public static func action(
        offsetX: Double, viewportWidth: Double, contentWidth: Double,
        currentPage: Int, pageCount: Int, isRTL: Bool,
        isDragging: Bool, isDecelerating: Bool, isTurningByTap: Bool
    ) -> Action
    public static func isCaughtInFlight(offsetX: Double, viewportWidth: Double, contentWidth: Double) -> Bool
    /// `true` for a pull that asks for the next volume, `false` for the previous one, `nil` for neither.
    public static func pullPastEnd(
        offsetX: Double, velocityX: Double, viewportWidth: Double, contentWidth: Double, isRTL: Bool
    ) -> Bool?
}
```

`action` is not asked while the rule sleeps; sleeping is the caller's (Task 5). Its order: dragging leaves; decelerating stops at the current page's place when within `placeTolerance` of it and no tap is turning, and leaves otherwise; at rest, more than `placeTolerance` from `nearestPlace` puts back to the current page's place, and anything else leaves.

- [ ] **Step 1: Write the failing tests.** Width 1032, ten pages (content 10320) unless said:

| Test | Input | Expect |
|---|---|---|
| `restsAtAPlace` | offset 3096, page 3, at rest | `.leave` |
| `putsBackAMoveThatIsNobodys` | offset 2838, page 3, at rest | `.putBack(toX: 3096)` |
| `leavesAFinger` | offset 2838, page 3, dragging | `.leave` |
| `leavesARunToAPage` | offset 2838, page 3, decelerating | `.leave` |
| `stopsARunThatHasArrived` | offset 3096.3, page 3, decelerating | `.stop(atX: 3096)` |
| `doesNotStopATapsTurn` | the same, `isTurningByTap` | `.leave` |
| `letsAJumpToAnotherPageStand` | offset 4128, page 3, at rest | `.leave` |
| `withinHalfAPointIsAtRest` | offset 3096.4, page 3, at rest | `.leave` |
| `verticalBookCountsFromTheRight` | `isRTL`, offset 7000, page 2, at rest | `.putBack(toX: 7224)` |
| `onePageBook` | content 1032, offset 30, page 0 of 1, at rest | `.putBack(toX: 0)` |
| `endOfContentIsAPlace` | content 10820, eleven pages, page 10, at rest: offset 9788 / offset 9600 | `.leave` / `.putBack(toX: 9788)` |
| `caughtInFlight` | offset 3256 (160 from a place) / offset 3246 (150 from it); 15% of the width is 154.8 | `true` / `false` |
| `pullPastTheStart` | offset -104, velocity 0 / offset -50, velocity -0.36 / offset -50, velocity -0.2 | `false` / `false` / `nil` |
| `pullPastTheEnd` | offset 9288 + 104, velocity 0 / offset 9288 + 50, velocity 0.36 | `true` / `true` |
| `pullInAVerticalBook` | `isRTL`, offset 9288 + 104 / offset -104 | `false` / `true` |
| `pullInAOnePageBook` | content 1032, offset 104 / offset -104 | `true` / `false` |
| `noPullInsideTheBook` | offset 3000, velocity 2 | `nil` |

- [ ] **Step 2: Run them.** `--filter BookPagedRestTests`. Expected: they do not compile.
- [ ] **Step 3: Implement `BookPagedRest`.**
- [ ] **Step 4: Run them.** Expected: PASS. Mutations: each of the four constants changed, the `isRTL` flip removed, `nearestPlace` used where the current page's place belongs.
- [ ] **Step 5: Commit.** "Say where a paged iOS /book may rest".

### Task 3: A left-to-right book is a whole number of pages wide

**Files:**
- Modify: the generator, `syncPagedWidth`
- Test: the on-screen tests

- [ ] **Step 1: Write the failing test.** `@Test("A paged book is a whole number of pages wide", arguments: ["en", "ja"], [false, true])`, `func wholePagesWide(_ edition: String, _ twoColumns: Bool)`: a `PagedBook` (give it a `twoColumns` parameter for `twoColumnOnWideScreens`), ready; with `w` the web view's width and `c` the scroll view's content width, expect `abs(c - (c / w).rounded() * w) < 0.5`, and for every page `k` of `currentSnapshot.pageCount` that `BookChapterBoundaryDetector.contentOffsetX(forPage: k, ...)` with the real `c` is a multiple of `w` within 0.5 and equals `k * w` from the reading side.
- [ ] **Step 2: Run it.** Expected: the "en" cases fail if the last page is short; report it if they already pass, and say which font size makes one fail.
- [ ] **Step 3: Add the end element** as the spike does (`taiyaku-book-ltr-end`: removed at the top of `syncPagedWidth`, added when the left-to-right width is more than half a point short of a whole page).
- [ ] **Step 4: Run the on-screen tests.** Expected: PASS. Mutation: the element left out.
- [ ] **Step 5: Commit.** "Make a left-to-right iOS /book a whole number of pages wide".

### Task 4: The scroll view pages, and the hand-built swipe goes

**Files:**
- Modify: the controller: `configureWebView`, `updateGestureAvailability`, `showPage`, `layPageCover`, `handleTap`, the `UIScrollViewDelegate` extension, the `UIGestureRecognizerDelegate` extension, and the properties named below
- Test: the on-screen tests

**Interfaces:**
- Consumes: `BookPagedRest.pullPastEnd`, `BookChapterBoundaryDetector.pageIndex(forOffsetX:...)`.
- Produces, for the tests and for Task 5 and Task 6:
  - `private func pagedDragWillEnd(offsetX: CGFloat, velocityX: CGFloat, targetOffsetX: CGFloat, fingerAt: CGPoint)`, called by `scrollViewWillEndDragging` with the scroll view's values, and `internal func pagedDragWillEndForTesting(offsetX: CGFloat, velocityX: CGFloat, targetOffsetX: CGFloat)` beside the other `ForTesting` methods.
  - `private func restOnPagedPage(_ page: Int)`: sets `currentPageIndex`, asks for the anchor with that page and reports progress, and does nothing when the page is the current one.
  - `lastSwipeTurn` becomes `private var lastSwipeTurn: TimeInterval?`, set by `pagedDragWillEnd` when it changes the page or asks for a volume.

- [ ] **Step 1: Replace the nine pan tests with failing ones.** Delete `swipeLiftsThePageCover` through `swipeDuringSlideTurnsAPage`, `StagedPan`, `PagedBook.send` and `flickForward`. `PagedBook` gains `func endDrag(toPage page: Int, velocityX: CGFloat = 0)` (calls `pagedDragWillEndForTesting` with the scroll view's offset and that page's offset as the target, then moves the scroll view there without animation and calls `scrollViewDidEndDecelerating`) and `func pull(pastBy share: CGFloat, velocityX: CGFloat = 0)` (calls it with an offset that far past the nearer end). New tests, each on a ready book of more than six pages unless said:
  - "A drag takes down the cover of the turn before it": `turnToNextPage()`, require `cover != nil`, call `scrollViewWillBeginDragging`, expect `cover == nil`.
  - "A swipe's end sets the page and reports it at once", arguments `["en", "ja"]`: `endDrag(toPage: 1)`; expect `page == 1` and one more report before the scroll view is moved; after it, the scroll view stands at `contentOffsetX(forPage: 1, ...)` for that edition's direction.
  - "A swipe that ends where it began reports nothing": `endDrag(toPage: 0)`; expect no new report and `page == 0`.
  - "A swipe during a tap's slide turns a page": `.slide`, `turnToNextPage()`, `scrollViewWillBeginDragging`, `endDrag(toPage: 2)`; expect `page == 2`.
  - "A touch that swipes a page is not a tap as well": `endDrag(toPage: 1)` and a staged tap at once; expect `page == 1` after 300 ms.
  - "A pull past an end asks for the next volume", arguments `["en", "ja"]`: at the last page `pull(pastBy: 0.11)` raises `boundaryReports` by one; `pull(pastBy: 0.05)` does not; `pull(pastBy: 0.05, velocityX:)` at 0.36 towards the end does. A staged tap at once after it turns nothing.
  - "A book of one page can be pulled both ways": a book of one short block; each pull of 0.11 raises `boundaryReports`, and `page` stays 0.
  - "A drag that ends before the book is ready changes nothing": call `pagedDragWillEndForTesting` before `isReady`; expect no report and `page` unchanged once ready.
  - "A paged book's scroll view pages, and a scrolling one does not": `isScrollEnabled`, `isPagingEnabled`, `alwaysBounceHorizontal`, `isDirectionalLockEnabled` true in paged layout; after `applyPreferences` to `.scroll`, `isPagingEnabled` false and `isScrollEnabled` true; back in `.paged`, all four true again.
- [ ] **Step 2: Run them.** Expected: they do not compile.
- [ ] **Step 3: Switch the paging on and take the pan out.** Remove `handlePagedPan`, `snapToPage`, `pagedPanGesture`, `panStartOffsetX`, the pan's branch of `gestureRecognizerShouldBegin`, `PageSlide.thrown` and `thrownSlideTime`, `showPage`'s `waitingForPaint:` and `layPageCover`'s `afterPendingMove:`, each with whatever only it used. `updateGestureAvailability` sets the four scroll view properties.
- [ ] **Step 4: Write the delegate's part.** `scrollViewWillBeginDragging` in paged layout: `settlePageTransition(liftingCover: true)`, `cancelDelayedTurn()`, `markUserNavigationBegan()`. `pagedDragWillEnd`: a pull past an end (`BookPagedRest.pullPastEnd`) calls `onReachVolumeBoundary` with `.swipe` and the finger's place as shares of the view, and returns; otherwise `restOnPagedPage` of the target's page. `scrollViewDidEndDragging` without deceleration and `scrollViewDidEndDecelerating` call `restOnPagedPage` of the page at the resting offset. All of them return before the document is ready.
- [ ] **Step 5: Run the on-screen tests and `ReaderEngineTests`.** Expected: PASS. Mutations: the cover left standing, `restOnPagedPage` reporting at rest instead of at the release, the vertical flip of a pull dropped, `lastSwipeTurn` not set, the ready guard removed.
- [ ] **Step 6: Run the probe.** Expected and reported, not yet required to pass: swipes turn their pages; some paced steps end off a page's place or lose taps, which Tasks 5 and 6 fix. If the swipes do not pass, stop and report.
- [ ] **Step 7: Commit.** "Let the scroll view turn a paged iOS /book's pages".

### Task 5: The rule in the controller, and when it sleeps

**Files:**
- Modify: the controller: `scrollViewDidScroll`, `showPage`, `viewDidLayoutSubviews`, `scheduleResizeStyleFlush`, `applyStyleLive`, `scrollToAnchor`, `applySearchHitJS`, `openDocument(at:)`, `beginPageTransition`, `endPageTransition`
- Test: the on-screen tests

**Interfaces:**
- Consumes: `BookPagedRest.action`.
- Produces: nothing a later task names. How "asleep" is held is the implementer's choice (spec, "Left to the builder").

- [ ] **Step 1: Write the failing tests.**
  - "A move that is nobody's is put back", arguments `["en", "ja"]`: at page 2, `setContentOffset` a quarter of the width off, once animated and once not; expect the offset back at page 2's place within 0.5, at once for the unanimated one and within 500 ms for the animated one, `isDecelerating == false`, `page == 2`.
  - "A paged book has no up or down": set `contentOffset.y = 40`; expect 0.
  - "A relayout keeps the block and ends at a page", arguments: a change of font size through `applyPreferences`, and a change of the window's frame from 1024 by 768 to 768 by 1024: at page 3 take `firstBlock(ofPage: 3)`; after the change and a wait for the next snapshot, the block is on the page the reader reports, and the offset is within 0.5 of a multiple of the new width.
  - "A relayout during a tap's slide ends at a page": `.slide`, `turnToNextPage()`, change the frame at once; expect the same two things for page 1's first block.
  - "A jump lands and stays": `navigateToBlock` to a block on a far page; after the report, `pageOnScreen == page` and it is still so 300 ms later.
  - "A scrolling book is left alone": in `.scroll` layout, `setContentOffset(CGPoint(x: 0, y: 333), animated: false)` stays at 333.
  - "VoiceOver's scroll leaves a paged book at a page": `web.scrollView.accessibilityScroll(.left)`, wait 500 ms; expect the offset within 0.5 of a page's place and `pageOnScreen == page`.
- [ ] **Step 2: Run them.** Expected: the first two and the VoiceOver one fail; note which of the relayout tests pass already, and make each of those fail by a mutation once the rule is in.
- [ ] **Step 3: Ask the rule in `scrollViewDidScroll`.** In paged layout, with the document ready, awake, and not inside the reader's own correction: y back to 0, then `BookPagedRest.action` with the scroll view's `isDragging` and `isDecelerating` and whether a tap is turning; `.putBack` and `.stop` set the offset without animation. `showPage` stops a decelerating scroll view before it moves it.
- [ ] **Step 4: Make it sleep in the spec's three spans.** Opening: as `afterScrollViewFollows` has it. A relayout: from `viewDidLayoutSubviews` seeing a new size, or from `applyStyleLive` when no size changed, until the web page has answered and the scroll view stands at the page (reuse `afterScrollViewFollows`). A jump: until the web page answers. A tap's turn does not put it to sleep, so `isProgrammaticScroll`'s two meanings are told apart here.
- [ ] **Step 5: Run the on-screen tests.** Expected: PASS, three runs in a row (`-test-iterations 3`). Mutations: the put-back removed, the relayout's sleep removed, the sleep never ended, a tap's turn made to sleep, y left alone.
- [ ] **Step 6: Run the probe.** Expected: the paced "still taps" steps now pass; the "edge taps" steps may still lose taps (Task 6).
- [ ] **Step 7: Commit.** "Keep a paged iOS /book at a page whatever WebKit scrolls".

### Task 6: Taps, and WebKit's double taps

**Files:**
- Modify: the controller: `handleTap`, `showPage`'s two `UIView.animate` calls, the `UIGestureRecognizerDelegate` extension
- Test: the on-screen tests

**Interfaces:**
- Consumes: `BookPagedRest.isCaughtInFlight`.
- Produces: `private func prepareForTouch()`, called from `gestureRecognizer(_:shouldReceive:)` for the reader's tap recogniser, and `internal func prepareForTouchForTesting()`.

- [ ] **Step 1: Write the failing tests.**
  - "A touch switches WebKit's double taps off in a paged book": count the enabled `UITapGestureRecognizer`s with `numberOfTapsRequired == 2` and `numberOfTouchesRequired == 1` on the web view's scroll view and its direct subviews; require at least one after the book is ready; after `prepareForTouchForTesting()` expect none.
  - "A touch leaves them alone in a scrolling book": the same count is unchanged by `prepareForTouchForTesting()` in `.scroll` layout.
  - "Paged again after scrolling, a touch switches them off": `.paged`, `.scroll`, `.paged` through `applyPreferences`, then as the first test.
  - "A tap's turn lets touches through", arguments `[.slide, .fade]`: during the turn the animations on the cover and the web view allow user interaction (the implementer picks how the test reads that; if it cannot be read from the layer, say so and let the probe's "swipe forward and a tap at once" step stand for it).
- [ ] **Step 2: Run them.** Expected: the first and third fail.
- [ ] **Step 3: Implement.** `prepareForTouch` notes whether the touch caught a page in flight (`isCaughtInFlight` and no tap turning) and switches the recognisers off in paged layout. `handleTap` drops a tap whose touch caught a page. Both animations get `.allowUserInteraction`. The tap that comes with a swipe is dropped within `oneTouchWindow` of `lastSwipeTurn`, as before.
- [ ] **Step 4: Run the on-screen tests.** Expected: PASS. Mutations: the switch-off skipped, done in scroll layout too.
- [ ] **Step 5: Run the probe, both tests.** Expected: every required step passes. Then two mutations seen to fail it: the switch-off removed (an "edge taps" step turns fewer than 12), and the put-back removed (a "still taps" step rests off a page's place).
- [ ] **Step 6: Commit.** "Keep WebKit's double taps out of a paged iOS /book".

### Task 7: The spec's checks, the notes, and the gate

**Files:**
- Modify: `docs/notes.md` (new section "iOS /book reader: the scroll view pages a paged book (2026-12-24)"; the paragraphs about the hand-built swipe in "iOS /book reader: the blank frame on a page turn (2026-12-22)")

- [ ] **Step 1: The checks no test settles.** For each, a run and one line of result; a check that cannot be made is written down as not measured, with what was tried, and never as passed.
  - Check 3, the part no test stages: a turn of the device while a finger holds the page between two pages (a probe step, if XCUITest can turn the device during a press).
  - Check 4: record the probe's swipe and flick steps with `simctl io recordVideo` and read the frames for partly blank ones with `evidence/flash/tools/swipe.py` from the lane's state directory, as the notes' "blank frame" section describes.
  - Check 5: a selection dragged to the page's edge (a probe step, printed), and arrow keys and space from a hardware keyboard if the simulator can be sent them.
  - Check 6: the probe's required steps with Reduce Motion on in the simulator.
  - Check 7: the "double tap on a word" line now, against Task 1's. If a word was selected then and is not now, stop and ask Davey.
- [ ] **Step 2: Write the notes section**: the two faults, each with its cause and the figures in the spec's "What the spike found" (the lane's handoff has the full ones and the names of the runs), the two fixes that failed, the probe's results on the final code, and each check's result. Cut the hand-built swipe's paragraphs in the 2026-12-22 section down to what was tried and why it was dropped.
- [ ] **Step 3: Check every figure and name** the notes and the README gained against the run or the code it cites.
- [ ] **Step 4: Run `scripts/check-all.sh --local-only`** with its output in a log file, and quote its closing line.
- [ ] **Step 5: Commit.** "Record why the scroll view pages the iOS /book reader".
- [ ] **Step 6: Hand back.** The whole-branch review, Davey's try on the iPad (`scripts/try-app.mjs`, their yes first) and the pull request are the coordinating session's, not this task's.
