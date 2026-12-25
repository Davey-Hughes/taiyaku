# iOS /book reader: the scroll view turns a paged book's pages

2026-12-23. Approved by Davey the same day. Written against the branch `ios-ebook-turns`, six commits on main at `c76146a5`. File names are under `clients/ios/Packages/TaiyakuKit`; the reader is `Sources/ReaderEngine/TaiyakuBookReaderViewController.swift` and its web page is built by `TaiyakuBookHTMLGenerator.swift` beside it.

## Intent and why

A swipe in a paged book is drawn by the reader itself. Its own pan recogniser sets the scroll view's offset, and the release slides a picture of the page by a transform. Four versions of that slide went onto Davey's iPad and none felt right: "it still doesn't quite have the momentum expected", and "if you try to swipe multiple pages, it has to come to a complete stop before you can pick up swiping again, which feels weird on iOS".

A throwaway build that let the web view's scroll view page by itself did feel right: "the swipe is ideal", and, once two faults with rapid taps were fixed, "ok it feels good". This change builds that properly. The spike's code is on the local branch `spike-ios-native-paging`, every change marked `SPIKE`; it is the reference for behaviour and is not merged.

## Goals

1. A swipe in a paged book is the scroll view's own: it follows the finger, carries its speed, and the next touch can catch the page in flight.
2. Every tap in a page zone turns one page, at any pace a hand keeps.
3. A paged book never rests between two pages and never moves up or down.
4. A tap's turn looks as it does now: the old page stays until the new one is painted, then Slide, Fade or Instant.
5. The hand-built swipe and its tests are gone, not left unreached.
6. A test with real touches covers swipes and paced taps.

## Non-goals

- Chapters on their own pages. That is the next PR.
- Scroll layout, the EPUB file reader (`BookReaderViewController`) and the comic reader.
- The faults listed under "Left as it is".

## Anti-goals

- Another slide of our own with a curve or a duration to tune.
- A guard that works by waiting: a delay, or a check some time after a touch.
- WebKit API that is not public, in the app. (The real-touch test is another matter; see "Tests".)

## How it works today

- **The page.** A whole edition is one web page of columns, and a page is one viewport's width of it. In a vertical book (`isVerticalMode()`) pages run right to left: page 0 is at the scroll view's largest x.
- **Paged layout.** `updateGestureAvailability` switches the web view's scroll view off and the reader's pan recogniser on. `handlePagedPan` moves the offset with the finger, and on release `snapToPage` calls `showPage` with `.thrown`.
- **A tap.** `handleTap` asks the web page what was hit, `TaiyakuBookTapRouter.decide` picks a zone, and `performPageTurn` calls `showPage`: the scroll view moves at once under a cover, a picture of the old page, and the new page comes in once `afterPaint(ofPage:)` says WebKit has painted it.
- **Jumps and relayouts.** The web page scrolls itself (`window.scrollTo` in the bridge) and the scroll view follows with one of WebKit's next commits. `isProgrammaticScroll` is set until the web page answers; `beginPageTransition` sets the same flag for a tap's turn.
- **WebKit by itself.** With the scroll view off, WebKit never scrolls or magnifies the book: `_scrollToRect` and `_zoomToCenter` return early. With it on, they act.

## What the spike found

The figures go into `docs/notes.md` with this change. In short:

- **A page stuck between two pages.** WebKit takes two quick taps for a double tap and brings the tapped paragraph to the middle of the view with an animated `setContentOffset`: in two columns, a quarter of a page off, where the book stays. On the simulator 4 of 5 steps of taps at a hand's pace ended stuck. Putting back any move that is not a finger's, the scroll view's own or the reader's ended it: all 5 steps turned every page.
- **Taps that pause.** Where a double tap finds nothing to magnify (the outer margin), WebKit centres the tapped point inside a 0.25 s animation. The put-back holds the page, but no touch reaches the app while the animation runs. On the iPad four gaps of 391 to 458 ms opened in taps 145 ms apart; on the simulator 12 taps turned 8 pages. Switching WebKit's one-finger two-tap recognisers off at every touch ended it: 12 for 12, and on the iPad 58 touches with no put-back at all.
- **Tried and dropped.** `touch-action: manipulation` on `html, body` (still 6 steps stuck), and making WebKit's two-tap recognisers wait on the reader's tap (every second tap lost).

## Approaches

**A. The web view's own scroll view pages the book, and the reader keeps WebKit's own moves out (picked).** This is what Davey felt on the iPad. The cost is two pieces of code that undo what WebKit does by itself. If a later iOS moves the two-tap recognisers, taps may pause again; the page still cannot stick.

**B. A scroll view of the reader's own does the paging and sets the web view's offset each frame; the web view's scrolling stays off.** WebKit then never moves the book, and neither piece is needed. But nothing of it is built, and whether WebKit paints in time when it hears offsets without a drag is not known. It needs a new spike and another round on the iPad. It is the fallback if a check under "Checks before the pull request" cannot be made to pass.

**C. Tune the reader's own slide again.** Four tries did not get there.

**D. One web view a page.** The book is one document of columns; this is a different reader.

Picked A, on the recommendation of the session that wrote this; Davey approved it with the design.

## The design

### Paging

In paged layout the web view's scroll view has `isScrollEnabled`, `isPagingEnabled`, `alwaysBounceHorizontal` and `isDirectionalLockEnabled` on. In scroll layout it is as on main. The reader's pan recogniser is removed.

When a drag begins (`scrollViewWillBeginDragging`) the reader ends a tap's turn that is still under way and takes its cover down: the finger moves the page itself, which a cover would hide.

### Which page the book is at

A tap's turn sets `currentPageIndex` before the move, and every answer of the web page that carries metrics sets it (`updateMetrics`), except that a sync asked for with a page keeps that page. Both are as now. A swipe adds two places:

1. `scrollViewWillEndDragging` sets it to the page the scroll view is heading for, and asks for the anchor and reports progress then, not when the page comes to rest.
2. `scrollViewDidEndDragging` without deceleration and `scrollViewDidEndDecelerating` set it to the page the scroll view rests at. This corrects 1 when a page caught in flight is let go elsewhere.

The offset of a page and the page at an offset are one pair of pure functions, used by taps, the scroll view's delegate and the rule below. `BookChapterBoundaryDetector.contentOffsetX(forPage:...)` is the existing half; the spike wrote a second copy (`pagedRestOffsetX`, `pagedPage(atOffsetX:)`), which is not kept as a copy.

### The rule that keeps the book at a page

In paged layout, with the document ready, the scroll view may be off a page's place only while one of these holds:

- a finger is dragging it,
- it is decelerating to a page,
- the reader is setting the offset itself.

"Off a page's place" means more than half a point from the nearest page's place, whichever page that is. Any other move that leaves it there is put back at the current page's place in the same call of `scrollViewDidScroll`, which also ends an animation WebKit started. A move that lands on another page's place stands: that is how the scroll view follows a jump of the web page, and nothing else moves the book by whole pages. The offset's y is set back to 0 in every case: the content is as tall as the view, and the scroll view bounces that way all the same.

Two more parts of the rule come from the spike:

- A scroll view within half a point of its page's place that still counts as decelerating is stopped there. Otherwise it takes the next touch as one that stops it, and that tap turns nothing.
- `showPage` stops a scroll view that is still decelerating before it moves it.

The rule stays awake during a tap's turn. It sleeps in three spans:

- While a document opens, until the scroll view stands at the page (`afterScrollViewFollows`, as now).
- During a relayout (`applyStyleLive`), until the web page has answered and the scroll view stands at the page that results. This wait is new: a relayout changes the width of a page or of the content, so the offsets in between are no page's place.
- During a jump on an open document (`scrollToAnchor`, a search hit), until the web page answers, which is when `isProgrammaticScroll` clears today. Nothing is added: the scroll view goes from one page's place to another, which the rule lets stand, and the finding under "Left as it is" stays as it is.

Today `isProgrammaticScroll` means both "a tap's turn" and "a jump or relayout", so the two have to be told apart.

A change of the view's size starts a relayout 80 ms later (`scheduleResizeStyleFlush`). The rule sleeps from the size change on, not from the relayout: between the two the old offset is not a multiple of the new width, and a put-back there would move the book before the web page has noted its place.

### WebKit's double taps

At every touch in paged layout the reader switches off each enabled `UITapGestureRecognizer` with two taps and one touch on the web view's scroll view and its direct subviews. WebKit switches one on again with each paint, so once is not enough. Only public UIKit API is used.

In scroll layout nothing is switched off, and WebKit's own re-enabling brings the recognisers back after a change of layout.

Compare editions has a double tap of its own (a sentence pair's highlight). It is made of two of the reader's single taps in `TaiyakuBookTapRouter` and does not use WebKit's recognisers.

### Taps

Zones, the router, the cover, the wait for the paint and the three transitions stay as they are. Three things change:

- A touch that comes down on a page more than 15% of the width from a page's place, with no tap's turn under way, stops the page and turns nothing. Closer than that, it is an ordinary tap.
- A tap's animations allow touches (`.allowUserInteraction`), so that a swipe can start during one.
- A tap that arrives with a swipe's turn is still dropped (`lastSwipeTurn`, `oneTouchWindow`); `scrollViewWillEndDragging` sets the time.

### The ends of the book

At the first or the last page, a pull past the end by a tenth of the width, or a flick there faster than 0.35 points a millisecond, calls `onReachVolumeBoundary` with `.swipe` and the finger's place. The scroll view springs back by itself. In a vertical book forward is towards smaller x. A tap past an end does what it does now.

### The web page

A left-to-right book's scroll width becomes a whole number of pages (the spike's `taiyaku-book-ltr-end` element), as `taiyaku-book-rtl-end` already does for a vertical book. A paging scroll view rests its last page at the end of the content, so the end has to be a page's place.

### Reduce Motion

A swipe still follows the finger and settles as any scroll view does on iOS; a tap's turn is Instant, as now. This is this session's call, not Davey's word: the hand-built swipe ended without a slide under Reduce Motion.

### What goes

- `handlePagedPan`, `snapToPage`, `pagedPanGesture`, `panStartOffsetX` and the pan's branch of `gestureRecognizerShouldBegin`.
- The thrown slide: `PageSlide.thrown`, `thrownSlideTime`, `showPage`'s `waitingForPaint:` and `layPageCover`'s `afterPendingMove:`, each with whatever only it used.
- The nine tests in `Tests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests.swift` that call the pan handler, from `swipeLiftsThePageCover` to `swipeDuringSlideTurnsAPage`. What each one guarded that still holds (a drag takes the cover down, a swipe is not a tap as well, a short swipe goes back, a swipe during a tap's slide turns a page) gets a test against the scroll view.
- The spike's turn log and the `jsMs` and `selected` fields it added to the bridge.
- The branch's paragraphs in `docs/notes.md` about the hand-built swipe, which never reached main, are cut down to what was tried and why it was dropped.

## Tests

- **Pure, on macOS (`ReaderEngineTests`).** The page-and-offset functions and the rule's decision, for both directions, a one-page book and a content width that is not a whole number of pages.
- **On the simulator (`ReaderOnScreenTests`).** A move that is not a finger's is put back (an animated `setContentOffset` from the test stands in for WebKit's). A drag's end sets the page and reports progress. A pull past each end asks for the next volume, in both directions. A relayout at page N with the rule live keeps the block. Every page of a vertical book and the last page of a left-to-right book, in one and two columns, is a place the scroll view rests at. The two-tap recognisers are off after a touch in paged layout and not touched in scroll layout.
- **With real touches.** The spike's touch probe goes into the repository as `clients/ios/TouchProbe/`: an XcodeGen project with an app that hosts the reader alone over a generated book, and a UI test that sends real touches. Its sources are not on either branch: they are in the lane's state directory, which the handoff names, under `scratch/spike-native/touch-probe` (`Sources`, `UITests`, `project.yml`, whose package path becomes relative). The probe only prints today; failing is new work. It fails when a required step turns the wrong number of pages or the book rests off a page's place. Required: taps, swipes forward and back, a swipe with a tap, taps that slide 14 points, flicks left, down and up, slants of 13 and 24 degrees, and taps at a hand's pace (300 to 600 ms) in a column and in the outer margin. Run and printed, not required: taps 50 to 67 ms apart (the event player lost touches there, and no hand taps that fast), flicks of 25 points to the right (one became a swipe back, which is the scroll view's to decide) and the slant of 37 degrees. `XCUICoordinate.tap()` waits for the app to be idle before each tap and cannot keep a pace, so the paced taps use XCUIAutomation's own event classes, looked up by name at run time. That is undeclared API in a test that never ships; if the classes are gone the test fails and says so. It runs locally, as the other simulator tests do, by a command in `clients/ios/README.md`. This is this session's call: the staged swipes passed twice on things Davey then felt, and both rapid-tap faults were found only this way.
- Each new test is seen to fail on the defect it names (AGENTS.md).

## Checks before the pull request

The spike was tried by hand and by the touch probe only. Each of these is settled by a test above or by a run whose result goes into `docs/notes.md`. One that cannot be made to pass comes back to Davey before more is built.

1. The package's `ReaderEngineTests` and `ReaderOnScreenTests` pass. The spike never ran them.
2. Every page of a vertical book, and the last page of a left-to-right one, rests exactly in place.
3. A turn of the device, a change of size and a change of text size at page N leave the book at the same block, at a page's place, also when a finger is on the page.
4. No partly blank frame while the scroll view decelerates after a flick, read from a recording as the notes' "blank frame" section does.
5. Moves WebKit starts for other reasons are put back and do no harm: a selection dragged to the edge, and arrow keys and space on a hardware keyboard. The `/book` reader has no page-turn keys of its own, and this change adds none.
6. Reduce Motion on: taps are Instant, a swipe pages, nothing else moves.
7. Whether a double tap selected a word on main, and whether it still does. If this change takes that away, ask Davey.
8. VoiceOver's three-finger scroll does no worse than on main.
9. Davey tries the final build on the iPad before the merge (`scripts/try-app.mjs`; each install needs their yes).

Not known and not a check: whether WebKit's `willStartZoomOrScroll` is left open by an animation that the rule ends. The spike showed no sign of it.

## Docs

- `docs/notes.md`: a new section with the cause and the measurements of both faults, the two fixes that failed, and the results of the checks.
- `clients/ios/README.md`: how to run the touch probe.
- No open item closes or opens with this change unless Davey files one from "Left as it is".

## Left as it is

Older than this branch, or outside it. None is filed in `docs/status.md`.

- Text selected by taps held about 175 ms back to back turns every later tap into nothing (`page(hasSelection: true)` routes to `none`). Seen on the simulator only.
- In scroll layout a double tap presumably scrolls the paragraph to the middle, on main too. Not looked at.
- `firstBlockOnScreen` walks every block from the start of the book at each turn (3 to 23 ms on the iPad at pages 124 to 174 of 328).
- In Compare editions a tap in a page zone waits 200 ms, and each new tap cancels the one waiting.
- A swipe on a slant of 37 degrees turns no page.
- The four findings of the branch's review that are older than it: a search hit or `navigateToBlock` that does not wait for the scroll view, settings changed while the reader is not ready, the EPUB file reader's early paint, and `guard !isPageTransitioning` in the pan handler (which goes with the handler).

## Left to the builder

- The names and the shape of the pure functions and of the rule, and where they live.
- How "the rule sleeps" is held: a flag, a counter or a state.
- What a swipe under way does when a relayout begins, so long as check 3 holds.
- Which of the touch probe's diagnostics stay.
- Whether `scrollsToTop` needs to be off in paged layout.

## As built, 2026-12-24

Where the build differs from the text above, or settles what it left open. The figures are in `docs/notes.md`, "iOS /book reader: the scroll view pages a paged book (2026-12-24)".

- **The rule sleeps in a fourth span.** It sleeps from a change of the view's width until the book is laid out for it, for as long as that width and the one the pages were laid out for differ by more than a point (`isOffsetUnsettled`). A change of height alone puts it to sleep only once the relayout begins. The scroll view's delegate asks the same question, so a drag that ends or a run that comes to rest in any of the four spans sets no page.
- **A fourth thing changes for taps.** A tap's turn asked for in one of these spans is refused: it turns nothing. So taps are dead from a change of width until the scroll view has followed the new layout, which goal 2 does not say. And a touch in one of them never counts as catching a page in flight.
- **A flick at an end** asks for a volume only when the scroll view is more than half a point past that end as the finger lifts. A flick that UIKit has not moved the content for by then asks for nothing.
- **A drag that a relayout overtakes is void.** The reader switches the scroll view's pan recogniser off and on when it hears of a new size, when a relayout begins and when it ends, and takes no page from a swipe that was under way then. The book stays at the reader's page. A page that a swipe has already turned to is kept.
- **A page from the scroll view is taken only within two of the reader's own.** UIKit can name one many pages away after a change of size. Such a swipe turns nothing, and the scroll view goes back to the reader's page.
- **Check 3 holds**, with real touches: a window made narrower and as wide as before, and a device turned and turned back, leave the book at its page, and a device turned while a finger holds the page between two pages leaves it at the page it is laid out at. For that the web page keeps the place of the reader's last turn or jump through a relayout, where main takes it anew each time and loses a page. A change of the text's size is held by the package's tests, not by real touches.
- **Two more sentences above do not hold.** After a change to scroll layout WebKit does not bring all of its double taps back by itself: it left one of three off, so the reader switches on those that it has switched off. And an animated `setContentOffset` from a test cannot stand in for WebKit's: in the test's window it never moves the scroll view. That an animated move is put back, the touch probe shows.
- **The touch probe's required steps** are those that `clients/ios/README.md` lists under "Testing the /book reader with real touches", not the list under "Tests".
- **`scrollsToTop` is left on.** A paged book has no up for it to scroll to.
- **Six items are open for what is left,** O997 to O1002 in `docs/status.md`; O1001 is the jump under "Left as it is".
