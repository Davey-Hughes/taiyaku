# Taiyaku iOS Seamless Next-Volume Flow Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a unified two-step end-of-volume notification and flicker-free in-place next-volume handoff across both the iOS manga reader and EPUB reader.

**Architecture:** Resolve the next same-media-kind volume and carried-over edition locally from `CatalogStore` via a pure-Swift `NextVolumeResolver`, drive both readers with a shared `EndOfVolumeStateMachine` + `EndOfVolumeCoordinator` + Liquid Glass `EndOfVolumeBannerView` in `ReaderEngine`, and swap `ReaderSession` in place inside a `ReaderSessionHostView` wrapping `ReaderPresentationView` so `RootNavigationView`'s `.fullScreenCover` never dismisses between volumes.

**Tech Stack:** Swift 6 / SwiftPM (`TaiyakuKit`), SwiftUI, UIKit (`UICollectionView`, `WKWebView`), GRDB (`CatalogStore`), `TaiyakuDesign` Liquid Glass primitives, XcodeGen.

**Spec:** `docs/superpowers/specs/2026-12-13-ios-next-volume-design.md`

## Global Constraints

- **Parallel-branch isolation:** Do NOT edit `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookThemeCSSGenerator.swift` or `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookChapterBoundaryDetector.swift`. Keep edits to `BookReaderViewController.swift` minimal and localized.
- **Zero server / web / binary changes:** Do not touch Rust crates, `web/`, `Cargo.toml`, or commit binary assets.
- **Platform & test floor:** Deployment target is iOS 17.0+, universal iPhone + iPad. Guard UIKit/SwiftUI reader UI behind `#if canImport(UIKit)` so `swift test --package-path clients/ios/Packages/TaiyakuKit` runs cleanly on macOS.
- **Liquid Glass rules (`clients/ios/README.md`):** Use `TaiyakuDesign` primitives (`.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(), interactive: ...)` and `TaiyakuChromeMetrics`), never nest glass-on-glass, and preserve `#available(iOS 26.0, *)` + `.ultraThinMaterial`/Ink scrim fallbacks.
- **Exact timing & threshold values from spec:** `armDuration = 5.0`s, `endOfSeriesNoticeDuration = 2.5`s, `retriggerGuardInterval = 0.25`s, horizontal overscroll `36.0`pt (or velocity magnitude `> 0.35` within `2.0`pt of edge), vertical overscroll `44.0`pt (drag started within `24.0`pt of bottom).
- **Worktree isolation:** Execute implementation in a dedicated git worktree branched off `origin/main` (e.g., `.worktrees/ios-next-volume`, branch `feat/ios-next-volume`), and commit the spec and plan as the first commit on the feature branch.

## Review Focus

1. **Single-page comic volume (`slots.count == 1`):** `dragStartWasAtEnd` is immediately `true`; tapping backward or center must not trigger end-of-volume, while forward tap/swipe arms and then advances. (Pinned in Task 2 & Task 3.)
2. **Double-spread final slot (`currentPageIndex < totalPages - 1`):** A 2-page final spread (e.g., pages 198–199 of 200) is the last slot; completion flush before handoff must write `pageIndex = totalPages - 1` and `isCompleted = true`, not leave the volume incomplete at 198. (Pinned in Task 5.)
3. **Edition switch while armed:** Switching editions on the final page disarms the pill and re-resolves the next volume's carried-over edition key to the newly active edition. (Pinned in Task 1, Task 3, Task 4, Task 5.)
4. **Returning via "Back to \<Vol. N\>" after Vol. N was marked completed:** Restoring `previousSession` must land back on Vol. N's final page/locator rather than resetting to page 0 because Vol. N is now `isCompleted == true`. (Pinned in Task 5.)
5. **Target Volume N+1 progress state:** Resuming an in-progress Volume N+1 keeps its saved page/locator in the carried-over edition; opening an already-completed Volume N+1 restarts from page 0. (Pinned in Task 5.)

---

## File Structure

- **Create:**
  - `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/NextVolumeHint.swift` — lightweight `Sendable, Equatable` hint passed from `AppUI` into `ReaderEngine`.
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/NextVolumeResolver.swift` — pure-Swift series ordering, same-`MediaKind` filtering, edition carry-over, and short-label formatter.
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/EndOfVolumeCoordinator.swift` — pure-Swift `EndOfVolumeStateMachine` value type + `@MainActor @Observable` `EndOfVolumeCoordinator` with timer management.
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderEndBoundaryDetector.swift` — pure-Swift horizontal (LTR/RTL) and vertical overscroll/velocity end-boundary math shared by manga and EPUB scroll mode.
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/EndOfVolumeBannerView.swift` — shared Liquid Glass floating capsule pill (`#if canImport(UIKit)`).
  - `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/NextVolumeResolverTests.swift` — unit tests for resolver, short labels, and handoff session/progress lifecycle.
  - `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/EndOfVolumeTests.swift` — unit tests for `EndOfVolumeStateMachine`, `EndOfVolumeCoordinator`, and `ReaderEndBoundaryDetector`.
- **Modify:**
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderViewController.swift` — end-of-volume tap/swipe/keyboard triggers + initial page load failure hook.
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift` — wire `EndOfVolumeCoordinator`, `EndOfVolumeBannerView`, disarm hooks, and handoff callbacks.
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderViewController.swift` — minimal `onReachEndOfBook` callback in `turnToNextChapter()` + `.scroll`-mode bottom overscroll detection.
  - `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift` — wire `EndOfVolumeCoordinator`, `EndOfVolumeBannerView`, search-stepper coexistence, and disarm hooks.
  - `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` — extract `makeReaderSession`, add `nextVolumeResolution` & `recordSeriesProgressChange`, introduce `ReaderSessionHostView`, update `ReaderPresentationView` teardown & handoff-scoped comic error promotion + **Back to \<Vol. N\>**.

---

### Task 1: `NextVolumeHint` Model and `NextVolumeResolver`

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/NextVolumeHint.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/NextVolumeResolver.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/NextVolumeResolverTests.swift`

**Interfaces:**
- Consumes: `CoreModels.Volume`, `CoreModels.Edition`, `CoreModels.MediaKind`, `CoreModels.ReadingProgress`
- Produces:
  - `CoreModels.NextVolumeHint`:
    - `public struct NextVolumeHint: Sendable, Equatable` with `volumeID: String`, `currentShortLabel: String`, `nextShortLabel: String`, `nextVolumeTitle: String`
  - `AppUI.NextVolumeResolution`:
    - `public struct NextVolumeResolution: Sendable, Equatable` with `nextVolume: Volume`, `carriedEditionKey: String?`, `hint: NextVolumeHint`
  - `AppUI.NextVolumeResolver`:
    - `public static func shortLabel(for volume: Volume) -> String`
    - `public static func resolve(after currentVolume: Volume, in orderedSeriesVolumes: [Volume], activeMediaKind: MediaKind, activeEditionKey: String?, effectiveEditions: (Volume) -> [Edition]) -> NextVolumeResolution?`

- [ ] **Step 1: Write failing tests in `NextVolumeResolverTests.swift`**

Write Swift Testing (`import Testing`) tests covering:
- `shortLabelWholeAndFractionalVolumeNumber`: `volumeNumber: 1.0` → `"Vol. 1"`, `volumeNumber: 2.5` → `"Vol. 2.5"`, `volumeNumber: nil` → trimmed `volume.title`, empty/whitespace title → `"this volume"`.
- `resolveSelectsImmediateNextSameMediaKindVolume`: mixed series `[manga1, epub1, manga2, epub2]` returns `manga2` after `manga1` (skipping `epub1`) and `epub2` after `epub1`.
- `resolveCarriesOverActiveEditionKeyWhenPresent`: when `activeEditionKey == "jp"` and `manga2` has `"en"` (default) and `"jp"`, `carriedEditionKey == "jp"`.
- `resolveFallsBackToProgressThenDefaultThenFirstEdition`: when `manga2` lacks `"jp"`, picks `manga2.progress?.editionKey` if valid for `activeMediaKind`, else `isDefault`, else first matching edition; `carriedEditionKey` is `nil` when active key was not present (so `makeReaderSession` applies normal saved-progress/default resolution without locking `explicitEditionKey`).
- `resolveReturnsNilAtEndOfSeriesOrWhenCurrentNotInSeries`: last volume in series and ad-hoc volume absent from `orderedSeriesVolumes` both return `nil`.
- `resolveUpdatesCarriedEditionAfterEditionSwitch`: resolving after switching `activeEditionKey` from `"jp"` to `"en"` yields `carriedEditionKey == "en"`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter NextVolumeResolverTests`
Expected: FAIL (missing `NextVolumeHint` / `NextVolumeResolver`).

- [ ] **Step 3: Implement `NextVolumeHint.swift` and `NextVolumeResolver.swift`**

- In `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/NextVolumeHint.swift`: define `public struct NextVolumeHint: Sendable, Equatable` with public memberwise `init`.
- In `clients/ios/Packages/TaiyakuKit/Sources/AppUI/NextVolumeResolver.swift`:
  - `shortLabel(for:)`: format finite positive `volumeNumber` without trailing `.0` (`"Vol. \(formatted)"`), otherwise trimmed `volume.title` (falling back to `"this volume"` if empty).
  - `matchesMediaKind(_:volume:editions:)`: `.epub` if `volume.mediaKind == .epub || editions.contains { $0.mediaKind == .epub }`; `.comic` if `volume.mediaKind == .comic || editions.contains { $0.mediaKind == .comic }`.
  - `resolve(...)`: filter `orderedSeriesVolumes` to matching `activeMediaKind` (always keeping `currentVolume.id` if present), locate `currentVolume.id`, take `filtered[idx + 1]`. Compute `carriedEditionKey` as `activeEditionKey` if `nextFilteredEditions` contains an edition with `key == activeEditionKey` (else `nil`, letting `makeReaderSession` resolve saved progress → default → first). Build `NextVolumeHint` using `shortLabel(for: currentVolume)` and `shortLabel(for: nextVolume)`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter NextVolumeResolverTests`
Expected: PASS (all tests in `NextVolumeResolverTests`).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/CoreModels/NextVolumeHint.swift \
        clients/ios/Packages/TaiyakuKit/Sources/AppUI/NextVolumeResolver.swift \
        clients/ios/Packages/TaiyakuKit/Tests/AppUITests/NextVolumeResolverTests.swift
git commit -m "Add NextVolumeHint model and NextVolumeResolver for iOS"
```

---

### Task 2: Shared `EndOfVolumeCoordinator`, `ReaderEndBoundaryDetector`, and `EndOfVolumeBannerView`

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/EndOfVolumeCoordinator.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderEndBoundaryDetector.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/EndOfVolumeBannerView.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/EndOfVolumeTests.swift`

**Interfaces:**
- Consumes: `CoreModels.NextVolumeHint`, `CoreModels.ReadingDirection`, `CoreModels.PageLayoutMode`, `TaiyakuDesign` (`TaiyakuChromeMetrics`, `.taiyakuGlassSurface`)
- Produces:
  - `ReaderEngine.EndOfVolumeBannerState`: `.hidden`, `.armedNextVolume(NextVolumeHint)`, `.endOfSeries(currentShortLabel: String)`
  - `ReaderEngine.EndOfVolumeAction`: `.armed(NextVolumeHint)`, `.confirmed(NextVolumeHint)`, `.showEndOfSeries`, `.ignored`
  - `ReaderEngine.EndOfVolumeStateMachine` (pure value type):
    - `public static let defaultArmDuration: TimeInterval = 5.0`
    - `public static let defaultEndOfSeriesDuration: TimeInterval = 2.5`
    - `public static let defaultRetriggerGuardInterval: TimeInterval = 0.25`
    - `public mutating func handleAdvancePastEnd(nextVolume: NextVolumeHint?, currentShortLabel: String, now: Date) -> EndOfVolumeAction`
    - `public mutating func confirmArmedVolume() -> NextVolumeHint?`
    - `public mutating func disarm()`
  - `ReaderEngine.EndOfVolumeCoordinator` (`@MainActor @Observable`):
    - `public private(set) var bannerState: EndOfVolumeBannerState`
    - `public var isVisible: Bool`
    - `public func handleAdvancePastEnd(nextVolume: NextVolumeHint?, currentShortLabel: String, onConfirm: @MainActor (NextVolumeHint) -> Void)`
    - `public func confirmArmedPill(onConfirm: @MainActor (NextVolumeHint) -> Void)`
    - `public func disarm()`
  - `ReaderEngine.ReaderEndBoundaryDetector`:
    - `public static let horizontalOverscrollThreshold: Double = 36.0`
    - `public static let horizontalVelocityThreshold: Double = 0.35`
    - `public static let horizontalEdgeTolerance: Double = 2.0`
    - `public static let verticalOverscrollThreshold: Double = 44.0`
    - `public static let verticalBottomTolerance: Double = 24.0`
    - `public static func isAtHorizontalEnd(slotIndex: Int, slotCount: Int) -> Bool`
    - `public static func isAtVerticalBottom(contentOffsetY: Double, viewportHeight: Double, contentHeight: Double) -> Bool`
    - `public static func shouldTriggerHorizontalEnd(dragStartWasAtEnd: Bool, direction: ReadingDirection, contentOffsetX: Double, viewportWidth: Double, contentWidth: Double, velocityX: Double) -> Bool`
    - `public static func shouldTriggerVerticalEnd(dragStartWasAtBottom: Bool, contentOffsetY: Double, viewportHeight: Double, contentHeight: Double) -> Bool`
  - `ReaderEngine.EndOfVolumeBannerView` (`#if canImport(UIKit)`):
    - `public init(state: EndOfVolumeBannerState, onConfirmNextVolume: @escaping () -> Void)`

- [ ] **Step 1: Write failing tests in `EndOfVolumeTests.swift`**

Write Swift Testing tests covering:
- `stateMachineArmsOnFirstAdvanceAndConfirmsOnSecondAfterGuard`: `t=0` → `.armed(hint)`, `t=0.10` → `.ignored` (bounce guard < `0.25`s), `t=0.30` → `.confirmed(hint)` and state returns to `.hidden`.
- `stateMachineDirectPillConfirmBypassesBounceGuard`: `t=0` arms, `confirmArmedVolume()` immediately returns `hint` and clears state to `.hidden`.
- `stateMachineShowsEndOfSeriesWhenNoNextVolume`: `nextVolume == nil` returns `.showEndOfSeries` with `.endOfSeries(currentShortLabel: "Vol. 5")` on repeated advances, never confirming.
- `stateMachineDisarmClearsState`: arming then calling `disarm()` resets to `.hidden`; next advance re-arms rather than confirming.
- `coordinatorAutoDisarmsAfterTimeout`: instantiate `EndOfVolumeCoordinator(armDuration: 0.05, endOfSeriesDuration: 0.05, retriggerGuardInterval: 0.01)` and assert `bannerState` returns to `.hidden` after timeout.
- `boundaryDetectorHorizontalLTRAndRTL`:
  - LTR at end: `offsetX = maxOffsetX + 37` triggers; `offsetX = maxOffsetX` with `velocityX = 0.4` triggers; `dragStartWasAtEnd == false` does NOT trigger even with overscroll/velocity.
  - RTL at end (`displayIndex == 0`): `offsetX = -37` triggers; `offsetX = 0` with `velocityX = -0.4` triggers; positive velocity (swiping back) does NOT trigger; `dragStartWasAtEnd == false` does NOT trigger.
  - Single-slot comic (`slotCount == 1`): `isAtHorizontalEnd(slotIndex: 0, slotCount: 1) == true`; backward velocity (`velocityX < 0` in LTR or `velocityX > 0` in RTL) does NOT trigger.
- `boundaryDetectorVerticalScroll`: `isAtVerticalBottom` within `24`pt returns `true`; `offsetY > maxOffsetY + 44` triggers only when `dragStartWasAtBottom == true`; short content (`contentHeight <= viewportHeight`) sets `maxOffsetY = 0` and triggers on `offsetY > 44`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter EndOfVolumeTests`
Expected: FAIL (missing symbols).

- [ ] **Step 3: Implement `EndOfVolumeCoordinator.swift`, `ReaderEndBoundaryDetector.swift`, and `EndOfVolumeBannerView.swift`**

- `EndOfVolumeCoordinator.swift`: implement `EndOfVolumeStateMachine` and `@MainActor @Observable EndOfVolumeCoordinator` (with cancellable auto-disarm `Task`; fire `#if canImport(UIKit)` `UIImpactFeedbackGenerator(style: .light)` on arm and `.medium` on confirm).
- `ReaderEndBoundaryDetector.swift`: implement pure finite-guarded math matching the exact thresholds in Global Constraints.
- `EndOfVolumeBannerView.swift` (`#if canImport(UIKit)`): implement the floating Liquid Glass capsule matching spec §5.3:
  - `.armedNextVolume(let hint)`: tappable `Button` with `"End of \(hint.currentShortLabel) · Tap again for \(hint.nextShortLabel)"` + `chevron.forward` icon, `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(), interactive: true)`, light foreground + subtle shadow, and VoiceOver label/hint.
  - `.endOfSeries(let label)`: non-interactive capsule `"End of \(label) · End of series"` (or `"End of series"` if `label.isEmpty`) with `.taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(), interactive: false)`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter EndOfVolumeTests`
Expected: PASS (all tests in `EndOfVolumeTests`).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/EndOfVolumeCoordinator.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ReaderEndBoundaryDetector.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/EndOfVolumeBannerView.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/EndOfVolumeTests.swift
git commit -m "Add shared EndOfVolumeCoordinator, boundary detector, and Liquid Glass banner"
```

---

### Task 3: Manga Reader End-of-Volume Triggers, Keyboard Parity, and Handoff Failure Hook

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderViewController.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/EndOfVolumeTests.swift` (add controller-facing policy tests if extracted, plus Simulator build verification)

**Interfaces:**
- Consumes: `CoreModels.NextVolumeHint`, `EndOfVolumeCoordinator`, `ReaderEndBoundaryDetector`, `EndOfVolumeBannerView`
- Produces:
  - `MangaReaderViewController`:
    - `public var onReachEndOfVolume: (@MainActor () -> Void)?`
    - `public var onInitialPageLoadFailure: (@MainActor (String) -> Void)?`
    - `public override var canBecomeFirstResponder: Bool` (`true`) + hardware `keyCommands` (`Left`, `Right` respecting `readingDirection`, `Space`, `PageDown`, `PageUp`)
  - `MangaReaderView.init(...)` new optional parameters (defaulting to `nil` / `""` for backward source compatibility):
    - `currentVolumeShortLabel: String = ""`
    - `nextVolumeHint: NextVolumeHint? = nil`
    - `onAdvanceToNextVolume: (@MainActor () -> Void)? = nil`
    - `onInitialPageLoadFailure: (@MainActor (String) -> Void)? = nil`

- [ ] **Step 1: Wire end-of-volume boundary detection, keyboard commands, and initial-load failure in `MangaReaderViewController.swift`**

- Add `onReachEndOfVolume`, `onInitialPageLoadFailure`, `dragStartWasAtEnd: Bool = false`, `hasRenderedAnyPage: Bool = false`, `didReportInitialLoadFailure: Bool = false`.
- Reset `hasRenderedAnyPage` / `didReportInitialLoadFailure` only on init (not on edition swap where pages already rendered).
- In `collectionView(_:cellForItemAt:)`:
  - Mark `hasRenderedAnyPage = true` when a cached image hit is applied or when async `cache.image(...)` succeeds.
  - On non-cancellation `.failure` in `cellForItemAt`: if `!hasRenderedAnyPage && page == currentPageIndex && !didReportInitialLoadFailure`, set `didReportInitialLoadFailure = true` and call `onInitialPageLoadFailure?("Unable to load page \(page + 1). Check your connection or download this volume for offline reading.")`.
- In `stepForward(animated:)`: when `!slots.isEmpty` and `currentSlot == slots.count - 1`, call `onReachEndOfVolume?()` and return.
- Add `canBecomeFirstResponder` (`true`), call `becomeFirstResponder()` in `viewDidAppear`, and add `keyCommands` matching `BookReaderViewController`:
  - `inputLeftArrow` → `readingDirection == .rtl ? stepForward() : stepBackward()` (vertical: `stepBackward()`)
  - `inputRightArrow` → `readingDirection == .rtl ? stepBackward() : stepForward()` (vertical: `stepForward()`)
  - `" "` and `inputPageDown` → `stepForward()`
  - `inputPageUp` → `stepBackward()`
- Add `scrollViewWillBeginDragging(_:)` and `scrollViewWillEndDragging(_:withVelocity:targetContentOffset:)` on `MangaReaderViewController`:
  - Record `dragStartWasAtEnd` using `ReaderEndBoundaryDetector.isAtHorizontalEnd(...)` (for `.single`/`.doubleSpread`) or `ReaderEndBoundaryDetector.isAtVerticalBottom(...)` (for `.vertical`).
  - In `scrollViewWillEndDragging`, call `ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(...)` or `shouldTriggerVerticalEnd(...)`; if `true`, dispatch `onReachEndOfVolume?()` on main actor.

- [ ] **Step 2: Wire `EndOfVolumeCoordinator` and `EndOfVolumeBannerView` into `MangaReaderView.swift`**

- Add the new optional `init` parameters (`currentVolumeShortLabel`, `nextVolumeHint`, `onAdvanceToNextVolume`, `onInitialPageLoadFailure`) and forward `onReachEndOfVolume` + `onInitialPageLoadFailure` via `MangaReaderRepresentable`.
- Hold `@State private var endOfVolume = EndOfVolumeCoordinator()`.
- On `onReachEndOfVolume`: invoke `endOfVolume.handleAdvancePastEnd(nextVolume: nextVolumeHint, currentShortLabel: resolvedCurrentShortLabel) { _ in onAdvanceToNextVolume?() }`.
- Render `EndOfVolumeBannerView` anchored at bottom with `TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isPadLayout)` when `!bridge.showHUD && endOfVolume.isVisible`.
- Disarm (`endOfVolume.disarm()`) whenever: `bridge.snapshot.currentPageIndex` changes, `bridge.snapshot.activeEditionKey` changes, `bridge.showHUD` becomes `true`, or `showEditionSheet`/`showSettingsSheet` opens.

- [ ] **Step 3: Run SwiftPM tests and verify iPad Simulator build**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit`
Run: `xcodegen generate --spec clients/ios/project.yml && xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build`
Expected: `swift test` PASS; Simulator build SUCCEEDED.

- [ ] **Step 4: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderViewController.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift
git commit -m "Wire end-of-volume notification and keyboard navigation into manga reader"
```

---

### Task 4: EPUB Reader End-of-Volume Triggers and Shared Pill (Zero Vertical-Branch Collisions)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderViewController.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift`

**Interfaces:**
- Consumes: `CoreModels.NextVolumeHint`, `EndOfVolumeCoordinator`, `ReaderEndBoundaryDetector`, `EndOfVolumeBannerView`
- Produces:
  - `BookReaderViewController`:
    - `public var onReachEndOfBook: (@MainActor () -> Void)?`
  - `BookReaderView.init(...)` new optional parameters (defaulting to `nil` / `""` for backward source compatibility):
    - `currentVolumeShortLabel: String = ""`
    - `nextVolumeHint: NextVolumeHint? = nil`
    - `onAdvanceToNextVolume: (@MainActor () -> Void)? = nil`

- [ ] **Step 1: Add minimal `onReachEndOfBook` and scroll-mode bottom overscroll to `BookReaderViewController.swift`**

- Add `public var onReachEndOfBook: (@MainActor () -> Void)?` and `private var scrollDragStartWasAtBottom = false`.
- In `turnToNextChapter()` (`currentChapterIndex + 1 >= archive.spine.count`): call `onReachEndOfBook?()` when non-nil, falling back to `onNotice?("End of book")` when nil.
- In `scrollViewWillBeginDragging(_:)`: when `isChapterReady && preferences.layoutMode == .scroll && currentChapterIndex >= archive.spine.count - 1`, record `scrollDragStartWasAtBottom = ReaderEndBoundaryDetector.isAtVerticalBottom(contentOffsetY: Double(scrollView.contentOffset.y), viewportHeight: Double(webView.bounds.height), contentHeight: Double(scrollView.contentSize.height))`; otherwise set `false`.
- In `scrollViewWillEndDragging(_:withVelocity:targetContentOffset:)`: when `isChapterReady && preferences.layoutMode == .scroll && currentChapterIndex >= archive.spine.count - 1`, if `ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(dragStartWasAtBottom: scrollDragStartWasAtBottom, contentOffsetY: Double(scrollView.contentOffset.y), viewportHeight: Double(webView.bounds.height), contentHeight: Double(scrollView.contentSize.height))`, reset `scrollDragStartWasAtBottom = false` and dispatch `self?.turnToNextChapter()` on main actor.
- Confirm `BookThemeCSSGenerator.swift` and `BookChapterBoundaryDetector.swift` are completely unmodified.

- [ ] **Step 2: Wire `EndOfVolumeCoordinator` and `EndOfVolumeBannerView` into `BookReaderView.swift`**

- Add optional `init` parameters (`currentVolumeShortLabel`, `nextVolumeHint`, `onAdvanceToNextVolume`) and forward `onReachEndOfBook` through `BookReaderRepresentable`.
- Hold `@State private var endOfVolume = EndOfVolumeCoordinator()`.
- Suppress `showSearchStepperPill` and `minimalFooter` while `endOfVolume.isVisible` so bottom pills never stack awkwardly.
- Render `EndOfVolumeBannerView` anchored at bottom with `TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isPadLayout)` when `!bridge.showHUD && endOfVolume.isVisible`.
- Disarm (`endOfVolume.disarm()`) whenever: `bridge.snapshot.chapterIndex` changes, `bridge.snapshot.pageInChapter` changes, `bridge.showHUD` becomes `true`, `activeEditionKey` changes, or `showSearchPanel`/`showTOCSheet`/`showAppearanceSheet`/`showEditionSheet` opens.

- [ ] **Step 3: Run SwiftPM tests and verify iPad Simulator build**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit`
Run: `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build`
Run: `git diff --name-only` (confirm `BookThemeCSSGenerator.swift` and `BookChapterBoundaryDetector.swift` do NOT appear).
Expected: `swift test` PASS; Simulator build SUCCEEDED; zero edits to forbidden files.

- [ ] **Step 4: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderViewController.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift
git commit -m "Wire end-of-volume notification into EPUB reader"
```

---

### Task 5: In-Place Session Swap, Completion Flush, and Offline Handoff Recovery (`AppUI`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/NextVolumeResolverTests.swift` (add `AppEnvironment` handoff, progress flush, unread count, and error-promotion tests)

**Interfaces:**
- Consumes: `NextVolumeHint`, `NextVolumeResolver`, `MangaReaderView` (Task 3), `BookReaderView` (Task 4)
- Produces:
  - `AppEnvironment`:
    - `public func makeReaderSession(volume: Volume, editionKey: String? = nil, page: Int? = nil, bookLocator: BookLocator? = nil) -> ReaderSession`
    - `public func nextVolumeResolution(after volume: Volume, activeEditionKey: String?, activeMediaKind: MediaKind) -> NextVolumeResolution?`
    - `public func recordSeriesProgressChange(seriesID: String?)` (recalculates unread count and refreshes store without clearing `activeReaderSession`)
    - `public func completeVolumeForHandoff(volume: Volume, editionKey: String, mediaKind: MediaKind, totalPages: Int, finalChapterIndex: Int?)` (persists `isCompleted: true`, `pageIndex: max(0, totalPages - 1)`, non-debounced sync, and calls `recordSeriesProgressChange`)
  - `ReaderSessionHostView` (private view inside `AppRouter.swift`) hosting `ReaderPresentationView` in place inside `RootNavigationView`'s `.fullScreenCover(item: $environment.activeReaderSession)`

- [ ] **Step 1: Write failing handoff & lifecycle tests in `NextVolumeResolverTests.swift`**

Write Swift Testing tests against `AppEnvironment` (using in-memory / temp GRDB `DatabaseManager`) covering:
- `makeReaderSessionMatchesOpenReaderResumeAndCompletedRestart`: in-progress Volume 2 resumes at saved page `40`; previously completed Volume 2 restarts at page `0`; explicit `bookLocator` / `page` overrides completed restart (pinning **Back to Vol. N** restoration at final page/locator even after Vol. N is marked completed).
- `completeVolumeForHandoffMarksDoubleSpreadFinalSlotCompletedAndPreservesActiveSession`: even if Volume 1 was on spread starting at page `198` of `200`, `completeVolumeForHandoff` saves `pageIndex == 199`, `isCompleted == true`, decrements series `unreadCount`, and keeps `environment.activeReaderSession != nil`.
- `nextVolumeResolutionReflectsLiveCatalogAndEditionCarryOver`: returns Vol. 2 with carried-over `"jp"` edition key, and switches to `"en"` when called with `activeEditionKey: "en"`.
- `handoffComicAvailabilityErrorPromotesNilProviderOrZeroPageCount`: helper `AppEnvironment.handoffComicPreflightError(for:edition:directProvider:)` returns an error string when `makePageProvider` returns `nil` or `pageCount == 0`, and `nil` when a valid provider with pages exists (confirming single-volume `openReader` is unaffected).
- `deepLinkDuringHandoffStillDismissesCoverCleanly`: setting `activeReaderSession`, calling `completeVolumeForHandoff` (simulating swap to Vol. 2), then invoking `handleIncomingConnectURL(...)` clears `activeReaderSession` and promotes deferred connect request after `didDismissReaderSession()`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter NextVolumeResolverTests`
Expected: FAIL (missing `makeReaderSession`, `completeVolumeForHandoff`, `nextVolumeResolution`, `handoffComicPreflightError`).

- [ ] **Step 3: Implement `AppEnvironment` helpers, `ReaderSessionHostView`, and `ReaderPresentationView` handoff in `AppRouter.swift`**

- Extract `makeReaderSession(volume:editionKey:page:bookLocator:)` from `openReader(...)` so `openReader` delegates to it; when `bookLocator != nil`, honor it directly even if saved progress is `isCompleted == true`.
- Implement `nextVolumeResolution(after:activeEditionKey:activeMediaKind:)` querying `catalogStore.fetchVolumes(seriesID: volume.seriesID, includeEPUB: true)` and delegating to `NextVolumeResolver.resolve(...)`.
- Implement `recordSeriesProgressChange(seriesID:)` (recalculates unread count + `reloadFromStore()` without touching `activeReaderSession`).
- Implement `completeVolumeForHandoff(...)` writing `ReadingProgress(volumeID:, editionKey:, pageIndex: max(0, totalPages - 1), totalPages: max(1, totalPages), isCompleted: true, updatedAt: Date(), bookLocator: ...)` with `debounceSync: false`, then calling `recordSeriesProgressChange(seriesID: volume.seriesID)`.
- Implement `handoffComicPreflightError(for:edition:directProvider:)` for handoff-scoped nil/zero-page comic checks.
- Add `ReaderSessionHostView(initialSession:)`:
  - `@State private var currentSession: ReaderSession`
  - `@State private var previousSession: ReaderSession?`
  - Owns `onDisappear` → `environment.finishReaderSession(seriesID: currentSession.volume.seriesID)`.
  - Renders `ReaderPresentationView(session: currentSession, previousVolumeShortLabel: ..., onAdvanceToNextVolume: ..., onReturnToPreviousVolume: ..., onCloseReader: ...).id(currentSession.id)` inside a smooth `.easeInOut(duration: 0.18)` transition.
- Update `ReaderPresentationView`:
  - Remove `environment.finishReaderSession(...)` from `ReaderPresentationView.onDisappear` (keep cancelling `editionSwitchTask` and calling `flushPendingUserProgressIfNeeded()`). Route explicit Cancel/Close/onDismiss buttons to `onCloseReader()`.
  - Track `liveEditionKey` (seeded from `resolvedEditionKey`, updated in `handleReaderProgress` from `progress.editionKey` and on `switchBookEdition`) and `latestReportedProgress` so `nextVolumeResolution` always carries over the edition currently being read and `completeVolumeForHandoff` knows the exact `totalPages` (`max(activeEdition?.pageCount ?? 0, latestReportedProgress?.totalPages ?? 0, 1)`) and `finalChapterIndex` (`loadedEPUBArchive.map { max(0, $0.spine.count - 1) }`).
  - On `onAdvanceToNextVolume`: flush `pendingUserProgress`, call `environment.completeVolumeForHandoff(...)`, capture `previousSnapshotSession` pinned to the current volume's final page / final `BookLocator`, build `nextSession = environment.makeReaderSession(volume: resolution.nextVolume, editionKey: resolution.carriedEditionKey, page: nil)`, and hand `(previousSnapshotSession, nextSession)` to `ReaderSessionHostView`.
  - When `isHandoffSession` (`previousVolumeShortLabel != nil`) and target is comic:
    - After hydration (or immediately if not awaiting hydration), check `handoffComicPreflightError`; if non-nil, set `loadError`.
    - Pass `onInitialPageLoadFailure` to `MangaReaderView` setting `loadError = message`.
  - In `ReaderPresentationView`'s `"Unable to Open Volume"` error view, show a **Back to \<previousVolumeShortLabel\>** button (calling `onReturnToPreviousVolume()`) when `previousVolumeShortLabel != nil`.
- Update `RootNavigationView`'s `.fullScreenCover(item: $environment.activeReaderSession)` to render `ReaderSessionHostView(initialSession: session)`.

- [ ] **Step 4: Run full verification suite**

Run:
1. `swift test --package-path clients/ios/Packages/TaiyakuKit`
2. `xcodegen generate --spec clients/ios/project.yml`
3. `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build`
4. `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build`
5. `git diff --name-only origin/main...HEAD` (verify `BookThemeCSSGenerator.swift`, `BookChapterBoundaryDetector.swift`, Rust crates, and `web/` are untouched).

Expected: All SwiftPM tests PASS; both iPhone and iPad Simulator builds SUCCEED; zero forbidden file edits.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift \
        clients/ios/Packages/TaiyakuKit/Tests/AppUITests/NextVolumeResolverTests.swift
git commit -m "Add in-place next-volume session handoff and offline recovery"
```
