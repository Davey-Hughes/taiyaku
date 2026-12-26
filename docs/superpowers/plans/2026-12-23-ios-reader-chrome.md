# iOS reader controls and page edges: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ebook text that uses the whole screen, a chapter and progress line that stays put when the menu opens, and one layout of controls for the ebook and comic readers.

**Architecture:** `BookViewportMetrics` decides the page's top and bottom from the device and the height the reading line needs. The reading line and the edition pill are small shared views that each reader's menu uses. Two remembered choices (the paired view, the page layout) live in the preferences structs, so every caller gets them.

**Tech Stack:** Swift 6, SwiftUI, UIKit, WKWebView, Swift Testing. No new dependency.

**Spec:** `docs/superpowers/specs/2026-12-23-ios-reader-chrome-design.md`

Paths below are from `clients/ios/Packages/TaiyakuKit/`. RE is `Sources/ReaderEngine`.

## Global Constraints

- Deployment target iOS 17.0; the package also compiles and tests on macOS.
- Opening the menu, the status bar or a side panel never reflows the text.
- Preferences saved by an older build still load.
- Glass, colours and distances come from `TaiyakuDesign`. Colour the ebook menu with `.regularChrome`, the comic menu with `.mediaOverlay()`.
- Say "directory", never "folder". Comments give reasons, not history.
- Tests open no `UserDefaults`. Apply the defect a new test names by hand once and see it fail.
- Every icon-only button has an accessibility label.
- Builds share the Mac: start none while the one-minute load is over 24, and run one simulator job at a time.

## Review Focus

- Turning the switch while the menu is open: the text reflows once, at the same place, and closing the menu does not move it again. (Task 1)
- Largest accessibility text size: the reading line grows, and the text above still clears it. (Task 1)
- Two editions only, reading one: the companion list shows the other one, and a pick opens the paired view. (Task 3)
- A narrow phone with long edition names: the pill stays within the screen and both names shorten. (Task 3)
- A right-to-left comic: the pill names the right-hand edition on the right, and swapping keeps names and pages matched. (Task 5)

---

## Pull request 1: the ebook reader (branch `ios-reader-chrome`)

### Task 1: Page edges and the preference

**Files:**
- Modify: `Sources/CoreModels/BookReaderPreferences.swift`, `RE/BookThemeCSSGenerator.swift` (`BookViewportMetrics`, `hasMatchingLayoutPreferences`), `RE/TaiyakuBookPolicy.swift` (`preferencesAfterReset`), `RE/TaiyakuBookReaderViewController.swift` (`applyPreferences`, `resolvedViewportMetrics`), `RE/BookReaderViewController.swift` (`currentViewportMetrics`), `Sources/TaiyakuDesign/TaiyakuPalette.swift`
- Test: `Tests/CoreModelsTests/CoreModelsTests.swift`, `Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift`, `Tests/ReaderEngineTests/TaiyakuBookPolicyTests.swift`, `Tests/ReaderOnScreenTests/BookPageEdgesTests.swift`, `Tests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests.swift`

**Interfaces, produced:**
- `BookReaderPreferences.showsReadingLine: Bool` (default `true`)
- `BookReaderPreferences.pairedViewMode: BookEditionViewMode` (default `.compare`, never `.oneEdition`). Setting `editionViewMode` to a paired mode, in `init`, decoding or by assignment, sets it too.
- `TaiyakuChromeMetrics.hudContentInset: CGFloat = 16`, `.hudBottomPadding: CGFloat = 12`
- `BookViewportMetrics.readingLineReserve: Double`: from the bottom edge of the screen to the top of the line, 0 when it is hidden
- `BookViewportMetrics.resolve(width:height:safeAreaTop:safeAreaBottom:readingLineReserve:windowFillsScreen:previous:)`
- `BookViewportMetrics.windowFillsScreen: Bool`: whether the window covers its screen, in either orientation. Always true on iPhone

**Values:**
- Top: `safeAreaTop + 4` when `safeAreaTop > 40` (only a camera cutout is that tall; a status bar is not, so the menu's status bar cannot change it), else 16. In an iPad window that does not fill its screen 40 instead of 16, because iPadOS draws the window controls in its top left corner.
- Bottom with the line: `readingLineReserve + 10`. Without: `safeAreaBottom` when over 30 (a phone in portrait, whose rounded corners need it), else 16.
- Reserve: `bottomFloatMargin + hudBottomPadding + ceil(caption line height)`, the height from `UIFont.preferredFont(forTextStyle: .caption1)` for the view's traits. The text size counts only up to `accessibility1`, where the line stops growing too. Pad layout is regular width and regular height.
- While the height is within 1 pt of `previous`, the top is kept if `windowFillsScreen` is the same, and the bottom if the reserve is.
- The floor of `bottomInset` in `init` becomes 16.

- [ ] **Step 1: Write the failing tests**

```swift
// CoreModelsTests
// An old payload without the new keys, with "editionViewMode":"interlinear"
#expect(legacy.showsReadingLine)
#expect(legacy.pairedViewMode == .interlinear)
var prefs = BookReaderPreferences()
#expect(prefs.pairedViewMode == .compare)
prefs.editionViewMode = .interlinear
prefs.editionViewMode = .oneEdition
#expect(prefs.pairedViewMode == .interlinear)
// and it survives encode + decode

// BookThemeCSSGeneratorTests; the three existing resolve tests take the new values
// iPad, 1032 x 1376, safe top 0, 24 and 32, reserve 40, previous nil: top 16, bottom 50
// iPhone, 440 x 956, safe 59/34, reserve 48: top 63, bottom 58
// iPhone, same, reserve 0: bottom 34
// iPad, reserve 40 then 0 with previous: top kept, bottom 50 -> 16
// iPad, reserve 40, previous, safe top 0 -> 32: metrics equal
#expect(!BookThemeCSSGenerator.hasMatchingLayoutPreferences(shown, hidden))

// TaiyakuBookPolicyTests, in the reset test
#expect(reset.pairedViewMode == .interlinear)
#expect(reset.showsReadingLine)
```

- [ ] **Step 2:** On-screen test `hidingTheReadingLineKeepsThePlace` in `BookPageEdgesTests.swift`: open the sample book at a block past the first page, apply preferences with `showsReadingLine = false`, then expect the snapshot's `blockIndex` unchanged and the page's computed bottom padding smaller than before. Apply equal preferences again and expect no new style pass (the pattern is in the "guards equal and non-layout updates" test).
- [ ] **Step 3:** Run `swift test --no-parallel --filter 'CoreModelsTests|BookThemeCSSGeneratorTests|TaiyakuBookPolicyTests'`. Expected: does not compile, the members are missing.
- [ ] **Step 4:** Implement. In the `/book` controller `showsReadingLine` joins `styleChanged`, and the metrics that a style pass applies are recorded with `resizeDebounceState.recordApplied`; otherwise the next layout pass sees a difference and reflows again. Update every caller of `resolve`.
- [ ] **Step 5:** Run Step 3's command, then the on-screen suite: `xcodebuild test -scheme TaiyakuKit-Package -destination id=<simulator> -only-testing:ReaderOnScreenTests`. Expected: PASS.
- [ ] **Step 6:** Commit: `Start ebook text at the screen's edges`

### Task 2: One reading line for page and menu

**Files:**
- Create: `RE/ReadingLine.swift`
- Modify: `RE/TaiyakuBookReaderView.swift`, `RE/BookReaderView.swift` (`minimalFooter`, `bottomHUD`, both appearance sheets)
- Test: `Tests/ReaderOnScreenTests/ReadingLineTests.swift`

**Interfaces:**
- Consumes: `showsReadingLine`, `hudContentInset`, `hudBottomPadding`
- Produces: `struct ReadingLine: View { init(title: String, readout: String) }`, the row alone, in the menu's type: title `.caption`, readout `.caption.weight(.medium).monospacedDigit()`. The caller gives the colour.

- [ ] **Step 1:** Write `theLineStandsWhereTheMenuShowsIt`: host the page's line and the menu's bottom bar in a window of 1376 x 1032 (regular) and of 402 x 874 (compact), read both rows' frames in window coordinates, and expect origin and size equal within 0.5 pt.
- [ ] **Step 2:** Run it. Expected: does not compile.
- [ ] **Step 3:** Implement. Both places in both readers use `ReadingLine` with the same two strings, those the menu shows today. The page's line ignores the bottom safe area as the menu does, and has `horizontalFloatMargin + hudContentInset` at the sides and `bottomFloatMargin + hudBottomPadding` below. The menu's paddings come from the same constants. The line is drawn while reading only when `showsReadingLine`.
- [ ] **Step 4:** Add `Toggle("Show Chapter and Progress", isOn: $preferences.showsReadingLine)` as the last row of "Page Turns & Layout" in both appearance sheets.
- [ ] **Step 5:** Run the test. Expected: PASS. Change one side padding by hand, see it fail, put it back.
- [ ] **Step 6:** Commit: `Keep the chapter and progress line where the menu shows it`

### Task 3: Edition pill and companion choice

**Files:**
- Create: `RE/EditionPairPill.swift`
- Modify: `RE/TaiyakuBookReaderView.swift` (`editionMenu`, `compareHeaderBar`), `RE/TaiyakuBookPolicy.swift`
- Modify: `clients/ios/README.md` ("EPUB books (/book engine)")
- Test: `Tests/ReaderEngineTests/TaiyakuBookPolicyTests.swift`, `Tests/ReaderOnScreenTests/EditionPairPillTests.swift`

**Interfaces, produced:**
- `struct EditionPairPill<LeadingMenu: View, TrailingMenu: View>: View`, `init(leadingTitle: String, trailingTitle: String, leadingLabel: String, trailingLabel: String, role: TaiyakuGlassRole, canSwap: Bool, onSwap: @escaping () -> Void, @ViewBuilder leadingMenu: () -> LeadingMenu, @ViewBuilder trailingMenu: () -> TrailingMenu)`. The two labels are for VoiceOver. Use the glass modifier's own type for `role`. Always laid out left to right.
- `TaiyakuBookPolicy.viewModeAfterPickingCompanion(current: BookEditionViewMode, paired: BookEditionViewMode) -> BookEditionViewMode`

- [ ] **Step 1: Write the failing tests**

```swift
#expect(TaiyakuBookPolicy.viewModeAfterPickingCompanion(current: .oneEdition, paired: .interlinear) == .interlinear)
#expect(TaiyakuBookPolicy.viewModeAfterPickingCompanion(current: .oneEdition, paired: .compare) == .compare)
#expect(TaiyakuBookPolicy.viewModeAfterPickingCompanion(current: .compare, paired: .interlinear) == .compare)
// EditionPairPillTests: in 1376 pt with names "English" and "Japanese" the pill is under 400 pt wide and centred;
// in 402 pt with two 60-character names it stays 14 pt clear of both edges
```

- [ ] **Step 2:** Run both. Expected: do not compile.
- [ ] **Step 3:** Implement. Each name is at most 200 pt wide (regular) and shortens at its end. `compareHeaderBar` becomes the pill, with today's menus and labels.
- [ ] **Step 4:** In `editionMenu` show "Companion Edition" whenever two or more editions are selectable; tick the current companion only in a paired view. A pick calls `selectCompanionEdition`, then, when the mode changes, sets `preferences.editionViewMode` and calls `setEditionViewMode` as the View Mode buttons do, so the document loads once.
- [ ] **Step 5:** Run the tests. Expected: PASS. Update the README's bullet on Compare and Interlinear, and say there what the new switch does.
- [ ] **Step 6:** Commit: `Shrink the edition bar and open a paired view from the companion list`

### Task 4: Check, then Davey's test

- [ ] **Step 1:** `swift test --no-parallel` and `-only-testing:ReaderOnScreenTests`; compare any failure with main.
- [ ] **Step 2:** Review of the full branch diff by a fresh reviewer; fix every finding, nits included.
- [ ] **Step 3:** Ask Davey, then install with `scripts/try-app.mjs`. **No push and no pull request until Davey has tried it and said yes.**

---

## Pull request 2: the comic reader (branch `ios-comic-reader-chrome`, on top of pull request 1)

### Task 5: Editions button and pill

**Files:**
- Modify: `Sources/CoreModels/ReaderPreferences.swift`, `RE/MangaReaderView.swift` (`topHUD`, `compareSideLabelsRow`, `editionPickerPill`, `MangaReaderLayoutMenu`)
- Test: `Tests/CoreModelsTests/CoreModelsTests.swift`, `Tests/AppUITests/MangaCompareSessionTests.swift`

**Interfaces:**
- Consumes: `EditionPairPill`
- Produces: `ReaderPreferences.pageLayoutMode: PageLayoutMode` (default `.single`, never `.compare`; follows `layoutMode` as `pairedViewMode` follows `editionViewMode`); `MangaReaderLayoutMenu.pageLayoutModes: [PageLayoutMode]`, which replaces `availableLayoutModes` there and on `MangaReaderView`

- [ ] **Step 1: Write the failing tests**

```swift
#expect(MangaReaderLayoutMenu.pageLayoutModes == [.single, .doubleSpread, .vertical])
// old payload with "layoutMode":"compare": pageLayoutMode == .single
// layoutMode = .doubleSpread, then .compare: pageLayoutMode == .doubleSpread, also after encode + decode
// MangaReaderPreferencesIsolation.applying(to: spread, layoutMode: .compare, …).pageLayoutMode == .doubleSpread
```

- [ ] **Step 2:** Run them. Expected: do not compile.
- [ ] **Step 3:** Implement the preference, then the button, built as the ebook's: symbol and title by view, accent tint while comparing, icon only on a compact width. Its menu: "View Mode" (One edition, Compare editions; the second disabled without a second comic edition), Swap Editions while comparing, "Active Edition", and "Companion Edition" with two or more comic editions. Rows keep their downloaded and cloud marks, and the progress spinner stays while an edition loads. "One edition" returns to `pageLayoutMode` as it stands in this session. A companion pick calls `setCompanionEdition`, then sets the layout to `.compare`. Ticks follow `preferredLayoutMode`.
- [ ] **Step 4:** The pill replaces the two side labels while comparing. Its sides come from `MangaComparePolicy.sideOrder(readingDirection:)`, and each name's menu changes the edition on that side.
- [ ] **Step 5:** Run the tests. Expected: PASS. Commit: `Give the comic reader the ebook reader's edition controls`

### Task 6: Layout and page turn buttons

**Files:**
- Modify: `RE/MangaReaderView.swift` (`topHUD`, `bottomHUD`, `bottomHUDControlsRow` and its four controls)
- Modify: `clients/ios/README.md` ("Compare editions (Manga)", and the text on reading direction controls)
- Test: `Tests/ReaderOnScreenTests/MangaReaderControlsTests.swift`

- [ ] **Step 1:** Write `theTopBarHoldsTheOptions`: host the reader with its menu open at 1376 x 1032 and 402 x 874, and expect the elements labelled "Editions and View Mode", "Layout Mode" and "Page Turns" to be in the top quarter, inside the screen and not overlapping.
- [ ] **Step 2:** Run it. Expected: FAIL, they are not there.
- [ ] **Step 3:** Implement two round glass buttons after Editions, sized as the ebook's (40 pt, 36 pt compact):
  - "Layout Mode": the layout's icon; Single, Spread, Vertical, ticked by `preferredLayoutMode`; in Spread a "Regroup" section with today's actions and Reset. Accent tint while regroup points exist.
  - "Page Turns": an arrow in the reading direction; today's direction section, and an "Instant Page Turns" toggle. Accent tint while the direction is pinned.
- [ ] **Step 4:** Remove the controls row and its divider from the bottom bar; set the first guess of `bottomHUDHeight` to the new height.
- [ ] **Step 5:** Run the test. Expected: PASS. Update both README sections. Commit: `Move the comic reader's options to the top bar`
- [ ] **Step 6:** Repeat Task 4 for this branch.
