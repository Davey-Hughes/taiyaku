# iOS /book Reader: Highlight Match Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Edge taps turn the page at once in Compare editions, and "Highlight match" in the long-press menu lights a sentence and its match.

**Architecture:** A small `WKWebView` subclass adds the item to the system's edit menu. The page's bridge script names the sentence that holds the selection's first readable text and knows whether text was selected when a finger came down. The tap router loses its double tap and its delayed turn.

**Tech Stack:** Swift 6, UIKit, WKWebView, Swift Testing (`ReaderEngineTests` on macOS, `ReaderOnScreenTests` on a simulator), XCUITest and XcodeGen for the touch probe.

**Spec:** `docs/superpowers/specs/2026-12-24-ios-book-highlight-match-design.md`. Read it first.

## Global Constraints

- Paths without a directory are under `clients/ios/Packages/TaiyakuKit`. "The controller" is `Sources/ReaderEngine/TaiyakuBookReaderViewController.swift`, "the generator" is `TaiyakuBookHTMLGenerator.swift` beside it, "the on-screen tests" are `Tests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests.swift`. Find a function by name.
- The item's title is exactly `Highlight match`. It is there only while the view on screen is Compare editions. The system's own items stay.
- Only public UIKit and WebKit API in `Sources`; deployment target iOS 17.0.
- `ios-reader-chrome` is open on the same controller. Leave alone: `applyPreferences`, `scheduleResizeStyleFlush`, `applyStyleLive`, `applySearchHitJS`, `applyReconciledPosition`, the landing after a load, `TaiyakuBookReaderView.swift`, and the script's `savedAnchor`, `computeAnchor` and `applyStyle`.
- No test opens `UserDefaults(suiteName:)`, `UserDefaults()` or `UserDefaults.standard`.
- Comments say why, in the present tense, with no history. Say "directory".
- macOS tests: `swift test --no-parallel --package-path clients/ios/Packages/TaiyakuKit --filter <suite>`.
- On-screen tests, from the package directory: `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=<simulator>' -parallel-testing-enabled NO -only-testing:ReaderOnScreenTests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests CODE_SIGNING_ALLOWED=NO`. One level less runs nothing and passes.
- The probe: the command in `clients/ios/README.md`, "Testing the /book reader with real touches".
- One simulator run at a time, after the coordinator's word. Logs and derived data go outside the working tree.
- Each new test is seen to fail on the defect it names (docs/ci.md, "Hand-mutation, and the two ways it lies"); the task's report lists the mutations.
- Commit after each task with a plain sentence. Nothing is pushed, and nothing goes onto a device, without the maintainer's yes.

## Review Focus

1. **The touch that opens or uses the menu is also taken for a tap.** Holding a word and choosing the item turns no page. Pinned in Task 1 (probe).
2. **WebKit drops the selection before the reader asks about the tap.** The tap still turns no page. Pinned in Task 2 (on screen and probe).
3. **A selection that begins in the companion's column.** That sentence is the source, and the active edition's match is lit. Pinned in Task 1.
4. **Compare editions stacked, in a window narrower than 760 points.** The item is there and lights the pair, as the double tap does. It is gone from the next menu once the reader leaves Compare editions. Pinned in Task 1.
5. **Two quick taps at the edge on the same sentence.** Two pages turn and nothing is lit. Pinned in Task 2.

---

### Task 1: "Highlight match" in the menu

**Files:**
- Create: `Sources/ReaderEngine/TaiyakuBookWebView.swift`
- Modify: the controller (`configureWebView`, beside `highlightSentencePair`), the generator (`makeBridgeScript`), `clients/ios/TouchProbe/Sources/main.swift`, `clients/ios/TouchProbe/UITests/TouchTests.swift`, `clients/ios/README.md`
- Test: `Tests/ReaderEngineTests/TaiyakuBookHTMLGeneratorTests.swift`, the on-screen tests

**Interfaces:**
- Produces: `class TaiyakuBookWebView: WKWebView` with `static let highlightMatchTitle = "Highlight match"`, `var offersHighlightMatch: () -> Bool` (default false), `var onHighlightMatch: () -> Void`, and `override func buildMenu(with builder: any UIMenuBuilder)`.
- Produces, in the bridge: `takeSelectedSentence()`, which returns `{ edition, sentenceIndex }` for the sentence that holds the first readable text of `getRangeAt(0)` and drops the selection, or returns `null` and leaves the selection alone.
- Produces, in the controller: `private func highlightSelectedMatch()`, which calls `highlightSentencePair(editionKey:sentenceIndex:)` with the answer; `internal func highlightSelectedMatchForTesting()`.
- Produces, in the probe: `PROBE_COMPARE=<edition>` opens the book compared with that edition, and the state gains `lit`, 1 while `hasHighlightedSentencePair`.

- [ ] **Step 1: Prove the menu before anything else.** Write `TaiyakuBookWebView`: call `super`, return unless `builder.system == .context` and `offersHighlightMatch()`, then insert an inline `UIMenu` with one `UIAction` by `insertSibling(_:afterMenu: .standardEdit)`. Use it in `configureWebView`, with `effectiveViewMode() == .compare` behind `offersHighlightMatch`. Add `PROBE_COMPARE` and a new UI test `testComparedBook` with a required step "hold a word, then Highlight match": `press(forDuration: 0.8)` on a word in the middle third, then expect `Copy` and `Highlight match` both to appear within 2 s. Run that step alone with `TEST_RUNNER_PROBE_ONLY`. Expected: both appear without a page of the menu being turned. **If the item does not appear, or only behind the menu's arrow, stop and report; do not work around it.**
- [ ] **Step 2: Write the failing script tests** in `TaiyakuBookHTMLGeneratorTests`, on the DOM stub that is there: `takeSelectedSentence` is a function of the bridge; a selection from sentence 1 of `ja` into sentence 2 answers `ja` and 1 and calls `removeAllRanges`; a selection whose first readable text is outside `[data-sentence]`, and no selection, answer `null` and do not call it.
- [ ] **Step 3: Write the failing on-screen test** `highlightMatchLightsTheSelectedPair`, for the active edition's column and for the companion's. Select inside a sentence with `evaluateBridgeJSForTesting`, call `highlightSelectedMatchForTesting()`, then expect: `hasHighlightedSentencePair`; `[data-lit]` on that sentence and on its match in the other column and on nothing else; an empty `getSelection()`; the same page as before.
- [ ] **Step 4: Write the failing on-screen test** `highlightMatchIsOfferedOnlyInCompare`: `offersHighlightMatch()` of the web view on screen is true in Compare editions, at 1024 points and at 700, where the two editions are stacked, and false in one edition and interlinear.
- [ ] **Step 5: Run them.** Expected: the new tests fail for want of the script function and the controller's action.
- [ ] **Step 6: Implement** `takeSelectedSentence` and `highlightSelectedMatch`. A document replaced while the script answers lights nothing: compare `documentGeneration`, as `handleTap` does.
- [ ] **Step 7: Finish the probe step.** Tap `Highlight match`; the step requires 0 pages turned and `lit` 1 afterwards.
- [ ] **Step 8: Run** `TaiyakuBookHTMLGeneratorTests`, the on-screen tests and `testComparedBook`. Expected: all pass.
- [ ] **Step 9: README.** In "EPUB books (/book engine)", say in the Compare editions item that holding a word and choosing **Highlight match** lights the sentence and its match. In the probe's section, add `testComparedBook`, `PROBE_COMPARE` and `lit`.
- [ ] **Step 10: Commit.** "Offer Highlight match in the iOS book reader's text menu".

### Task 2: Taps act at once

**Files:**
- Modify: the controller (the tap types and `TaiyakuBookTapRouter`, `prepareForTouch`, `handleTap`, `routeTapPayload`, every call of `cancelDelayedTurn`), the generator (`handleTapAt`), `clients/ios/TouchProbe/UITests/TouchTests.swift`, `clients/ios/README.md`
- Test: `Tests/ReaderEngineTests/TaiyakuBookInteractionTests.swift`, `TaiyakuBookHTMLGeneratorTests.swift`, the on-screen tests

**Interfaces:**
- Consumes: `highlightSelectedMatchForTesting()`, `testComparedBook`, `lit` from Task 1.
- Removes: `.delayedTurnPage`, `.highlightSentencePair` (the tap decision, not the controller's function), `tapDisambiguationDelayMs`, `doubleTapWindowMs`, `doubleTapReachPt`, `isDoubleTap`, `TaiyakuBookPriorTap`, `pendingDelayedTurnWorkItem`, `cancelDelayedTurn`, and `TaiyakuBookTapContext`'s `priorTap`, `timestampMs` and `highlightedSentence`. `routeTapPayload` keeps its `timestampMs`: the turn's start time comes from it.
- Produces, in the bridge: `noteSelection()`, which remembers whether text is selected on the page on screen, and drops a selection that is not. `handleTapAt(x, y, isHold)` uses the note up, so each touch needs its own.
- Produces, beside the router: `TaiyakuBookTapRouter.longestTap: TimeInterval = 0.5`, UIKit's default for a long press. A touch held that long on text, a link or margin is a hold and not a tap, in every view, and does nothing. On a figure or a hidden interlinear line it acts as a tap.

- [ ] **Step 1: Rewrite the router's tests.** `compareEdgeTapsTurnAtOnce`: in `.compare`, x 900 and x 80 of 1024 give `.turnPage(forward: true)` and `.turnPage(forward: false)`, on a sentence and on the margin. `edgeTapTurnsWhileAPairIsLit`: the same with `hasHighlightedSentencePair: true`, in every view. `middleTapPutsTheHighlightOut`: x 512 gives `.clearSentenceHighlight` when lit and `.toggleHUD` when not; in scroll layout every x does. These replace `testCompareOuterThirdTapDelaysForDoubleTapSentenceHighlight` and `testDoubleTapSameSentenceClearsHighlight`. The tests for links, figures, hidden lines and right-to-left zones keep their expectations.
- [ ] **Step 2: Write the failing script tests.** With `noteSelection()` called while text is selected and the selection then gone, `handleTapAt` on a sentence, on a shown interlinear line and on the margin answers `{ kind: 'page', hasSelection: true }`; on a link, a figure and a hidden interlinear line it answers as without a selection. The same when text is selected at `handleTapAt` and was not at `noteSelection()`. `handleTapAt` calls `removeAllRanges` only when `noteSelection()` had found text selected: a selection made by this same touch stays.
- [ ] **Step 3: Write the failing on-screen tests.** `compareTapTurnsAtOnce`: after an edge tap the page has turned as soon as the script has answered, and two taps 100 ms apart at one point turn two pages with nothing lit. `edgeTapWhileLitTurnsAndClears` and `middleTapWhileLitOnlyClears`, lit through Task 1's hook. `tapWithTextSelectedTurnsNothing`, in one edition and compared, paged and scrolled: select, `prepareForTouchForTesting()`, drop the selection by script as WebKit may, tap; expect the same page, no `onToggleHUD`, and that the next tap turns the page (paged) or calls `onToggleHUD` (scrolled).
  `aHoldIsNoTap`, in one edition and compared: a touch that came down 0.5 s before its tap ended, at x 0.055 and at 0.5, turns no page, calls no `onToggleHUD` and leaves a lit pair lit; one of 0.3 s turns the page at 0.055.
- [ ] **Step 4: Move the old tests over.** `testLeavingCompareClearsSentenceHighlight` lights its pair through a selection and Task 1's hook. `compareTapBeforeTheRelayout` keeps its expectations with a wait of 500 ms in place of the removed constant.
- [ ] **Step 5: Run them.** Expected: the new tests fail on the delay, the eaten tap and the turned page.
- [ ] **Step 6: Implement.** The router: the highlight changes only what the middle does. The controller's `.turnPage` case puts a lit pair out, then calls `performPageTurn`. `prepareForTouch` calls `noteSelection()` before its guard for paged layout, once the document is ready. The reader's tap is a `UITapGestureRecognizer` subclass that measures the touch by its own two `UITouch.timestamp`s, and answers nil for a tap without a touch. `handleTap` tells `handleTapAt` whether the touch was a hold, and the script decides by what the finger was on.
- [ ] **Step 7: Add required steps to `testComparedBook`:** "8 taps on the right" (8 pages), a paced "6 still taps 250 ms apart" (6 pages), "a tap on the right while a pair is lit" (1 page, `lit` 0), "a tap on the right while a word is selected" (0 pages) followed by "a tap on the right after that" (1 page), and "4 holds of 0.8 s at the page's edge" at x 0.055 (0 pages), with a tap in the page's lower margin between two holds to drop the selection only where the reader turns nothing for it. Add the same edge-hold step to `testHorizontalBook`: the fault was measured there, 2 of 2.
- [ ] **Step 8: Run** all of `ReaderEngineTests`, the on-screen tests, `testComparedBook`, and the required steps of `testHorizontalBook` and `testVerticalBook` (`TEST_RUNNER_PROBE_REQUIRED=1`). Expected: all pass.
- [ ] **Step 9: README.** Add the new steps to the probe's list of required steps. `grep` the package for every name under "Removes": nothing is left.
- [ ] **Step 10: Commit.** "Turn the page at once in Compare editions on iOS".

## After the tasks

Rebase onto `origin/main`, a review of the whole branch by someone who wrote none of it, `scripts/check-all.sh --local-only`, and the maintainer's try on a device (`scripts/try-app.mjs`, asked first). Then the maintainer decides on the push and the pull request.
