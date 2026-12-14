# iOS EPUB Vertical Japanese & Furigana Controls Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add vertical Japanese layout (`writing-mode: vertical-rl` in paged and scroll modes), RTL progression (tap zones, swipes, slide transitions, keyboard arrows, scrubber), furigana show/hide controls, and upright 1–2 digit numbers (`tate-chu-yoko`) to the native iOS EPUB reader in `TaiyakuKit`.

**Architecture:** Extend `BookReaderPreferences` with `writingDirection` (`Auto`/`Horizontal`/`Vertical`) and `showFurigana`, detect Japanese books via OPF `dc:language` plus visible-text sampling in `ArchiveReader`, generate explicit horizontal/vertical CSS (using `-webkit-column-axis: horizontal` for 1-column and 2-column vertical spreads) and an axis-aware JS bridge with a 1px `#taiyaku-rtl-end` sentinel and DOM `tate-chu-yoko` wrapping in `BookThemeCSSGenerator`, mirror `UIScrollView` coordinates in `BookChapterBoundaryDetector`, and wire everything through `EPUBURLSchemeHandler`, `BookReaderViewController`, and `BookReaderView`.

**Tech Stack:** Swift 6.0, SwiftPM (`TaiyakuKit`), Swift Testing (`Testing`), `JavaScriptCore` (DOM bridge unit tests on macOS), UIKit / `WKWebView` / SwiftUI (iOS 17+), XcodeGen.

**Spec:** `docs/superpowers/specs/2026-12-13-ios-epub-vertical-japanese-design.md`

## Global Constraints

- Deployment target: iOS 17.0+, Swift 6.0, `TaiyakuKit` SwiftPM package (`clients/ios/Packages/TaiyakuKit`).
- All UIKit/WebKit/SwiftUI iOS code stays behind `#if canImport(UIKit)` so `swift test --package-path clients/ios/Packages/TaiyakuKit` runs cleanly on macOS.
- Liquid Glass rules (`clients/ios/README.md`): use `TaiyakuDesign` primitives, no nested glass-on-glass, native grouped `List` rows inside `BookAppearanceSheet`.
- `BookReaderPreferences` must decode new `Codable` properties with `decodeIfPresent` and safe defaults so existing `UserDefaults` payloads migrate seamlessly.
- Zero binary images in git; never commit signing overrides to `clients/ios/project.yml`.
- Preserve double-`rAF` snapshot-gated reveals and DOM anchor capture/restore across style changes and chapter transitions.

## Review Focus

1. **Publisher `vertical-rl` override when Horizontal is chosen:** When `isVertical == false`, `BookThemeCSSGenerator.makeCSS` must emit `writing-mode: horizontal-tb !important` on `html, body` so Japanese EPUBs with publisher vertical CSS cleanly reflow to horizontal (pinned in Task 3).
2. **Odd-column 2-page vertical spreads & single-page covers:** In vertical paged mode, `#taiyaku-rtl-end` must be inserted only when `pages > 1` so `scrollWidth == pages * W` exactly; single-page covers must advance/retreat chapters on modest RTL flicks without phantom pages (pinned in Task 4 and Task 5).
3. **Tate-chu-yoko boundary & search-highlight parity:** 3-digit numbers (`123`), digits touching full-width digits (`１2`, `1２`), digits inside `<rt>`/`<rp>`/`<pre>`/`<code>`, and numbers split by a `<mark class="taiyaku-search-hit">` boundary must not be combined, while `highlightSearchMatch` preserves exact UTF-16 offsets and scrolls to the match on the right vertical page (pinned in Task 4).
4. **Missing/`und` language metadata with cover at spine 0, plus pure-kanji Chinese vs Japanese:** Detection must skip non-HTML cover spine entries, identify Japanese text when `dc:language` is missing or `"und"`, and return `false` for pure-kanji Chinese text (pinned in Task 2).
5. **Legacy preferences decode & edition switching:** Decoding legacy `BookReaderPreferences` JSON without `writingDirection` or `showFurigana` must yield `.auto` and `true`; `BookReaderViewController.switchArchive` must recompute `isJapaneseBook`, `isVerticalMode`, `schemeHandler`, scrollView indicators/bounce, and snapshot RTL state (pinned in Task 1 and Task 6).

---

### Task 1: CoreModels — `BookWritingDirection`, `BookReaderPreferences` fields & Codable migration

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/BookReaderPreferences.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift`

**Interfaces:**
- Produces:
  - `public enum BookWritingDirection: String, Sendable, Hashable, Codable, CaseIterable, Identifiable` with cases `.auto` (`"Auto"`), `.horizontal` (`"Horizontal"`), `.vertical` (`"Vertical"`), and `public func resolvesToVertical(isJapanese: Bool, isOPFRTL: Bool) -> Bool`
  - `BookReaderPreferences.writingDirection: BookWritingDirection` (default `.auto`)
  - `BookReaderPreferences.showFurigana: Bool` (default `true`)

- [ ] **Step 1: Write the failing tests in `CoreModelsTests.swift`**

Add tests pinning:
```swift
@Test func bookWritingDirectionResolutionMatrix() {
    #expect(BookWritingDirection.auto.resolvesToVertical(isJapanese: true, isOPFRTL: true) == true)
    #expect(BookWritingDirection.auto.resolvesToVertical(isJapanese: true, isOPFRTL: false) == false)
    #expect(BookWritingDirection.auto.resolvesToVertical(isJapanese: false, isOPFRTL: true) == false)
    #expect(BookWritingDirection.vertical.resolvesToVertical(isJapanese: true, isOPFRTL: false) == true)
    #expect(BookWritingDirection.vertical.resolvesToVertical(isJapanese: false, isOPFRTL: true) == false)
    #expect(BookWritingDirection.horizontal.resolvesToVertical(isJapanese: true, isOPFRTL: true) == false)
}

@Test func bookReaderPreferencesVerticalAndFuriganaRoundTripAndLegacyDecode() throws {
    let custom = BookReaderPreferences(writingDirection: .vertical, showFurigana: false)
    let encoded = try JSONEncoder().encode(custom)
    let decoded = try JSONDecoder().decode(BookReaderPreferences.self, from: encoded)
    #expect(decoded == custom)
    #expect(decoded.writingDirection == .vertical)
    #expect(decoded.showFurigana == false)

    let legacyJSON = """
    {"theme":"sepia","fontFamily":"charter","fontSize":20,"lineSpacing":1.6,"marginSize":"wide","textAlignment":"justified","pageTransition":"fade","layoutMode":"paged","twoColumnOnWideScreens":true,"overridePublisherColors":false}
    """
    let legacy = try JSONDecoder().decode(BookReaderPreferences.self, from: Data(legacyJSON.utf8))
    #expect(legacy.writingDirection == .auto)
    #expect(legacy.showFurigana == true)
    #expect(legacy.theme == .sepia)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter CoreModelsTests`
Expected: FAIL — `cannot find 'BookWritingDirection' in scope`.

- [ ] **Step 3: Implement `BookWritingDirection` and update `BookReaderPreferences` in `BookReaderPreferences.swift`**

Add `BookWritingDirection` (`auto`, `horizontal`, `vertical`, `id`, `displayName`, `resolvesToVertical(isJapanese:isOPFRTL:)`), add `writingDirection: BookWritingDirection = .auto` and `showFurigana: Bool = true` to `BookReaderPreferences`, and decode both via `decodeIfPresent` in `init(from:)`.

- [ ] **Step 4: Run test to verify it passes**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter CoreModelsTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/CoreModels/BookReaderPreferences.swift \
        clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift
git commit -m "feat(ios): add BookWritingDirection and showFurigana to BookReaderPreferences"
```

---

### Task 2: ArchiveReader — `EPUBJapaneseDetector` & `EPUBArchive` Japanese detection

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBJapaneseDetector.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBArchive.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBArchiveTests.swift`

**Interfaces:**
- Consumes: `EPUBTextExtractor.isSearchableMediaType(_:)` and `EPUBTextExtractor.extractVisibleText(from:mediaType:)` in `ArchiveReader/EPUBSearchText.swift`.
- Produces:
  - `public enum EPUBJapaneseDetector`:
    - `public static func metadataHint(forLanguage language: String?) -> Bool?` (`true` for first subtag `ja`/`jpn`, `nil` for `nil`/empty/`und`, `false` for all other tags including `jav`/`jam`/`zh`/`en`)
    - `public static func isJapaneseText(_ sample: String) -> Bool` (`kana > 0 && (kana + kanji) * 2 > letters`)
  - On `EPUBArchive`:
    - `public nonisolated var metadataJapaneseHint: Bool?`
    - `public func detectIsJapanese() async -> Bool` (fast-paths `metadataJapaneseHint`, otherwise samples linear searchable spine items up to 4,000 letters or first 5 searchable spine items, skipping non-HTML covers)

- [ ] **Step 1: Write the failing tests in `EPUBArchiveTests.swift`**

Add tests pinning:
```swift
@Test func testJapaneseMetadataHintAndTextHeuristic() {
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "ja") == true)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "JA-JP") == true)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "jpn_JP") == true)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "en-US") == false)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "jav") == false)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "jam") == false)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "zh-Hans") == false)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: nil) == nil)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "  ") == nil)
    #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "und") == nil)

    #expect(EPUBJapaneseDetector.isJapaneseText("吾輩は猫である。名前はまだ無い。") == true)
    #expect(EPUBJapaneseDetector.isJapaneseText("日本語カタカナテスト") == true)
    // Pure-kanji Chinese has zero kana -> false.
    #expect(EPUBJapaneseDetector.isJapaneseText("天地玄黃宇宙洪荒日月盈昃辰宿列張") == false)
    #expect(EPUBJapaneseDetector.isJapaneseText("Hello world, this is English text.") == false)
}
```
And an async archive test building two synthetic EPUBs (both with `dc:language` `"und"` and an image cover at spine 0):
- One with Japanese XHTML at spine 1 -> `epub.metadataJapaneseHint == nil` and `await epub.detectIsJapanese() == true`.
- One with pure-kanji Chinese XHTML at spine 1 -> `await epub.detectIsJapanese() == false`.
- Plus verifying the existing `Botchan` (`dc:language` `"ja"`) EPUB returns `epub.metadataJapaneseHint == true` and `await epub.detectIsJapanese() == true`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter EPUBArchiveTests`
Expected: FAIL — `cannot find 'EPUBJapaneseDetector' in scope`.

- [ ] **Step 3: Create `EPUBJapaneseDetector.swift` and add `metadataJapaneseHint` / `detectIsJapanese()` to `EPUBArchive.swift`**

In `EPUBJapaneseDetector.swift`, classify scalars using `scalar.properties.isAlphabetic` (or `Character.isLetter`), kana ranges (`0x3040...0x309F`, `0x30A0...0x30FF`, `0x31F0...0x31FF`, `0xFF66...0xFF9D`), and kanji ranges (`0x4E00...0x9FFF`, `0x3400...0x4DBF`, `0xF900...0xFAFF`, `0x20000...0x323AF`). In `EPUBArchive.detectIsJapanese()`, check `metadataJapaneseHint` first; if `nil`, iterate `spine.filter(\.linear)` where `EPUBTextExtractor.isSearchableMediaType(item.mediaType)` (up to 5 items or 4,000 letters), concatenating extracted visible text and running `EPUBJapaneseDetector.isJapaneseText`.

- [ ] **Step 4: Run test to verify it passes**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter EPUBArchiveTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBJapaneseDetector.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBArchive.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBArchiveTests.swift
git commit -m "feat(ios): add Japanese EPUB language and text-heuristic detector"
```

---

### Task 3: ReaderEngine — Vertical, Furigana & Logical CSS Generation (`BookThemeCSSGenerator.makeCSS`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookThemeCSSGenerator.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift`

**Interfaces:**
- Consumes: `BookReaderPreferences.showFurigana` (Task 1).
- Produces:
  - `BookThemeCSSGenerator.uprightClassName = "taiyaku-upright"`
  - `BookThemeCSSGenerator.makeCSS(preferences: BookReaderPreferences, metrics: BookViewportMetrics, isVertical: Bool = false) -> String`

- [ ] **Step 1: Write the failing tests in `BookThemeCSSGeneratorTests.swift`**

Add tests pinning:
1. `testHorizontalCSSForcesHorizontalWritingModeAndLogicalHR`: `isVertical: false` emits `writing-mode: horizontal-tb !important`, `border-block-start: 1px solid`, `ruby rt` with `user-select: none !important`, and does NOT emit `ruby rt, ruby rp { display: none` when `showFurigana == true`.
2. `testShowFuriganaFalseHidesRubyRTAndRPInBothModes`: with `showFurigana: false`, both `isVertical: false` and `isVertical: true` emit `ruby rt, ruby rp` with `display: none !important`.
3. `testVerticalPagedSingleAndTwoColumnCSS`:
   - Phone (`390×844`, `marginSize: .normal` = `24px`): `writing-mode: vertical-rl !important`, `text-orientation: mixed !important`, `-webkit-column-axis: horizontal !important`, `column-count: 1 !important`, `width: 390.00px !important`, `column-gap: 48.00px !important`, `position: relative !important` on `html`, `.taiyaku-upright` with `text-combine-upright: all !important`.
   - iPad (`1024×768`, `twoColumnOnWideScreens: true`, `marginSize: .wide` = `38px`): `width: 512.00px !important` on `body`, `column-gap: 76.00px !important`, `max-block-size: 436.00px !important` on media.
4. `testVerticalScrollCSSOmitsHTMLOverflowXAutoAndDisablesColumns`: `isVertical: true, layoutMode: .scroll` emits `writing-mode: vertical-rl !important`, `height: 768.00px !important`, `overflow-y: hidden !important`, `column-count: auto !important`, and does NOT emit `overflow-x: auto`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookThemeCSSGeneratorTests`
Expected: FAIL — `extra argument 'isVertical' in call`.

- [ ] **Step 3: Update `BookThemeCSSGenerator.makeCSS` in `BookThemeCSSGenerator.swift`**

Implement the exact CSS rules from Spec §3 for `(isVertical: false, .paged)`, `(isVertical: false, .scroll)`, `(isVertical: true, .paged)`, and `(isVertical: true, .scroll)`, plus `uprightClassName = "taiyaku-upright"`, ruby `user-select: none`, conditional `ruby rt, ruby rp { display: none !important; }`, `.taiyaku-upright { text-combine-upright: all !important; -webkit-text-combine: horizontal !important; }`, and logical `hr` `border-block-start`.

- [ ] **Step 4: Run test to verify it passes**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookThemeCSSGeneratorTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookThemeCSSGenerator.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift
git commit -m "feat(ios): generate vertical-rl, furigana, and tate-chu-yoko CSS"
```

---

### Task 4: ReaderEngine — Axis-Aware JS Bridge, `#taiyaku-rtl-end` Sentinel & Tate-Chu-Yoko DOM Transform

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookThemeCSSGenerator.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift`

**Interfaces:**
- Consumes: `BookThemeCSSGenerator.uprightClassName`, `BookThemeCSSGenerator.searchHitClassName` (Task 3).
- Produces:
  - `BookThemeCSSGenerator.makeBridgeScript(viewportWidth: Double, viewportHeight: Double = 800, isPaged: Bool, isVertical: Bool = false) -> String`
  - JS API on `window.__taiyakuReader`:
    - `applyStyle(cssText, viewportWidth, viewportHeight, isPaged, isVertical)` (keeps backward compatibility if 3rd arg is boolean `isPaged` or full 5-arg call)
    - `computeMetrics()`, `scrollToProgress(fraction)`, `scrollToFragment(id)`, `highlightSearchMatch(query, occurrence, fallback)`, `clearSearchHighlight()` — all using the shared axis helper.

- [ ] **Step 1: Write the failing `JavaScriptCore` runtime tests in `BookThemeCSSGeneratorTests.swift`**

Add tests extending the existing `JavaScriptCore` DOM shim to verify:
1. `testBridgeScriptVerticalPagedAxisMetricsSentinelAndAnchors`:
   - Initializes bridge with `viewportWidth: 1024, viewportHeight: 768, isPaged: true, isVertical: true`, mock `scrollWidth = 6120` (6 pages minus 24px).
   - Verifies `#taiyaku-rtl-end` is created on `documentElement` with `left: -5120px` (and omitted when `pages == 1`).
   - Verifies `scrollToProgress(0)` calls `window.scrollTo(0, 0)` (`currentPage == 0`), `scrollToProgress(1)` calls `window.scrollTo(-5120, 0)` (`currentPage == 5`), and `computeMetrics()` at `window.scrollX = -1024` reports `currentPage == 1, pageCount == 6`.
   - Verifies `scrollToFragment` and `highlightSearchMatch` compute `W - rect.right - scrollX` and scroll to `-page * W` (testing `#pLast` at `rect.right = -4301` with `scrollX = 0` -> page `5` -> `window.scrollTo(-5120, 0)`).
   - Verifies `applyStyle(..., isVertical: false)` removes `#taiyaku-rtl-end`, unwraps `.taiyaku-upright`, and restores the visible paragraph anchor in LTR coordinates.
2. `testBridgeScriptVerticalScrollAxis`:
   - Initializes with `isPaged: false, isVertical: true`, `scrollWidth = 5148`, `viewportWidth = 1024`.
   - Verifies `scrollToProgress(0.5)` scrolls to `window.scrollTo(-2062, 0)` and `computeMetrics()` returns `progress` ≈ `0.5`.
   - Verifies `highlightSearchMatch` scrolls `window.scrollTo(-Math.max(0, start - W * 0.3), 0)`.
3. `testBridgeScriptTateChuYokoRulesAndSearchOffsetParity`:
   - Runs bridge on a synthetic Japanese chapter containing: `"第12章と3年、123人、１2個、1２個、<span>1</span><span>2</span>、<span>1</span><span>23</span>、<ruby>漢字<rt>12</rt></ruby>、<pre>45</pre>"`.
   - Verifies `12` and `3` are wrapped in `<span class="taiyaku-upright">`, while `123`, `１2`, `1２`, `1`+`23`, `<rt>12</rt>`, and `<pre>45</pre>` are NOT wrapped.
   - Verifies `highlightSearchMatch("12章", 0, 0)` finds the exact match, wraps it in `<mark class="taiyaku-search-hit">`, does not leave broken `.taiyaku-upright` inside `<mark>`, and after `clearSearchHighlight()` restores `<span class="taiyaku-upright">12</span>`.
   - Verifies `highlightSearchMatch("2章", 0, 0)` (splitting `12` mid-number) leaves the adjacent `1` unwrapped (stacked) while highlighted, and restores `<span class="taiyaku-upright">12</span>` after `clearSearchHighlight()`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookThemeCSSGeneratorTests`
Expected: FAIL — `extra arguments at positions #2, #4 in call` / missing `isVertical` support.

- [ ] **Step 3: Implement axis helper, `#taiyaku-rtl-end` sentinel, and tate-chu-yoko in `BookThemeCSSGenerator.makeBridgeScript`**

Refactor the bridge script around one `axis` helper covering all 4 `(isVertical, isPaged)` modes (exact formulas from Spec §4), wire `syncPagedWidth`, `computeMetrics`, `captureAnchor`, `restoreAnchor`, `scrollToProgress`, `scrollToFragment`, and `highlightSearchMatch` through it, skip `#taiyaku-rtl-end` in `searchNodeAncestorState`, and implement `applyUprightNumbers()` / `clearUprightNumbers()` integrated with `notifyReady`, `applyStyle`, `highlightSearchMatch`, and `clearSearchHighlight`.

- [ ] **Step 4: Run test to verify it passes**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookThemeCSSGeneratorTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookThemeCSSGenerator.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift
git commit -m "feat(ios): add vertical axis helper, RTL page sentinel, and tate-chu-yoko to JS bridge"
```

---

### Task 5: ReaderEngine — RTL Page Offset & Chapter Boundary Detection (`BookChapterBoundaryDetector`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookChapterBoundaryDetector.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift`

**Interfaces:**
- Produces:
  - `BookChapterBoundaryDetector.pageIndex(forOffsetX:viewportWidth:contentWidth:pageCount:isRTL: Bool = false) -> Int`
  - `BookChapterBoundaryDetector.contentOffsetX(forPage:viewportWidth:contentWidth:pageCount:isRTL: Bool = false) -> Double`
  - `BookChapterBoundaryDetector.resolveEndDragging(dragStartPage:pageCount:viewportWidth:contentWidth:contentOffsetX:targetOffsetX:velocityX:isRTL: Bool = false) -> BookChapterBoundaryAction`

- [ ] **Step 1: Write the failing tests in `BookThemeCSSGeneratorTests.swift`**

Add `testChapterBoundaryDetectorHandlesRTLVerticalPaging`:
- 3-page RTL chapter (`W = 1024`, `contentWidth = 3072`, `maxOffsetX = 2048`):
  - `contentOffsetX(forPage: 0, ..., isRTL: true) == 2048`, `page 1 == 1024`, `page 2 == 0`.
  - `pageIndex(forOffsetX: 2048, ..., isRTL: true) == 0`, `forOffsetX: 1024 == 1`, `forOffsetX: 0 == 2`.
  - Swiping left-to-right from page 0 (`velocityX: -0.9`, `targetOffsetX: 1024`) -> `.stayInChapter(targetPage: 1)`.
  - Over-pulling / flicking past page 2 (`dragStartPage: 2`, `contentOffsetX: -16`, `velocityX: -0.4`) -> `.nextChapter`.
  - Over-pulling / flicking back past page 0 (`dragStartPage: 0`, `contentOffsetX: 2070`, `velocityX: 0.4`) -> `.previousChapter`.
  - Cancelled over-pull at page 2 (`dragStartPage: 2`, `contentOffsetX: -36`, `velocityX: 0.45`) -> `.stayInChapter(targetPage: 2)`.
- Single-page RTL cover (`W = 1024`, `contentWidth = 1024`, `pageCount = 1`):
  - Flick left-to-right (`contentOffsetX: -14`, `velocityX: -0.35`) -> `.nextChapter`.
  - Flick right-to-left (`contentOffsetX: 14`, `velocityX: 0.35`) -> `.previousChapter`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter testChapterBoundaryDetectorHandlesRTLVerticalPaging`
Expected: FAIL — `extra argument 'isRTL' in call`.

- [ ] **Step 3: Implement `isRTL` mirroring and `contentOffsetX` in `BookChapterBoundaryDetector.swift`**

Mirror `offsetX`, `targetOffsetX`, and `velocityX` around `actualMaxOffsetX` when `isRTL == true` (`effectiveOffset = actualMaxOffsetX - safeOffset`, `effectiveTarget = actualMaxOffsetX - safeTarget`, `effectiveVelocity = -safeVelocity`) so all existing boundary thresholds and rapid-swipe guards apply identically. Add `contentOffsetX(forPage:viewportWidth:contentWidth:pageCount:isRTL:)`.

- [ ] **Step 4: Run test to verify it passes**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookThemeCSSGeneratorTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookChapterBoundaryDetector.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift
git commit -m "feat(ios): add RTL coordinate mirroring to BookChapterBoundaryDetector"
```

---

### Task 6: ReaderEngine — Wire `EPUBURLSchemeHandler`, `BookReaderViewController` & `BookReaderView` + Simulator Build

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/EPUBURLSchemeHandler.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderViewController.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift`

**Interfaces:**
- Consumes:
  - `BookWritingDirection`, `BookReaderPreferences.writingDirection`, `BookReaderPreferences.showFurigana` (Task 1)
  - `EPUBArchive.metadataJapaneseHint`, `EPUBArchive.detectIsJapanese()` (Task 2)
  - `BookThemeCSSGenerator.makeCSS(..., isVertical:)`, `makeBridgeScript(..., viewportHeight:, isVertical:)` (Tasks 3 & 4)
  - `BookChapterBoundaryDetector` `isRTL` overloads & `contentOffsetX` (Task 5)
- Produces:
  - `BookReaderSnapshot.isVertical: Bool` and `BookReaderSnapshot.isJapanese: Bool` (with `isRTL == isVertical`)
  - Complete vertical/RTL reading flow in `BookReaderViewController` and Appearance/HUD controls in `BookReaderView`.

- [ ] **Step 1: Update `EPUBURLSchemeHandler.swift`**

Store `private var isVertical: Bool` (initialized in `init` and updatable in `update(archive:preferences:metrics:isVertical:)`) and pass `isVertical` and `metrics.height` into `BookThemeCSSGenerator.makeCSS` and `BookThemeCSSGenerator.makeBridgeScript`.

- [ ] **Step 2: Update `BookReaderViewController.swift`**

Wire every vertical & RTL path per Spec §5:
1. Add `isVertical: Bool` and `isJapanese: Bool` to `BookReaderSnapshot` (defaulting `isVertical: false, isJapanese: false` if helpful, and passing actual values everywhere).
2. Track `private var isJapaneseBook: Bool` and `private var japaneseDetectionTask: Task<Void, Never>?`, initialized from `archive.metadataJapaneseHint ?? false`. Compute `private var isVerticalMode: Bool { preferences.writingDirection.resolvesToVertical(isJapanese: isJapaneseBook, isOPFRTL: archive.metadata.pageProgressionDirection == .rtl) }`, and set `isRTL` in `currentSnapshot` to `isVerticalMode`.
3. Add `resolveJapaneseDetectionIfNeeded()` called in `viewDidLoad()` and `switchArchive(...)`: cancels any prior detection task; in `switchArchive(...)`, immediately resets `isJapaneseBook = newArchive.metadataJapaneseHint ?? false`, calls `configureScrollViewMode()`, and passes `isVertical: isVerticalMode` into `schemeHandler.update(archive: newArchive, isVertical: isVerticalMode)`. If `archive.metadataJapaneseHint` is `nil`, spawns a `@MainActor` `Task` calling `await archive.detectIsJapanese()`, guards archive identity (`self.archive.fileURL == targetArchive.fileURL`), updates `isJapaneseBook`, and if `isVerticalMode` changed updates `schemeHandler`, `configureScrollViewMode()`, and triggers snapshot-gated live style update (or chapter reload if not yet ready) + `emitSnapshot()`.
4. Update `applyPreferences(_:)`: include `writingDirection` and `showFurigana` in `cssAffectingChange`; capture `wasVertical = isVerticalMode` before assigning `preferences = updated`; update `schemeHandler.update(preferences: updated, metrics: metrics, isVertical: isVerticalMode)` and `configureScrollViewMode()`; when `wasVertical != isVerticalMode` (and `!layoutChanged`), call `applyLiveStyleUpdate(metrics: metrics, withSnapshotReveal: true)` so switching vertical <-> horizontal preserves the DOM anchor with zero flash.
5. Update `applyLiveStyleUpdate(metrics:withSnapshotReveal:)` to pass `metrics.width, metrics.height, isPaged, isVerticalMode` into `window.__taiyakuReader.applyStyle(...)` and (when `withSnapshotReveal` is true) capture/reveal via `captureOrReusePageFlipSnapshot()` + `revealPageAfterWebKitPaint`.
6. Update `configureScrollViewMode()`, `handleTap(atXFraction:)` (`isRTL: isVerticalMode`), keyboard arrows (`←` next / `→` prev when `isVerticalMode`), scroll-mode `turnToNextPage`/`turnToPreviousPage` (horizontal `contentOffset.x` stepping when `isVerticalMode`), paged `moveToPage`/`jumpWithinCurrentChapter`/`handleChapterReady` fast path (using `BookChapterBoundaryDetector.contentOffsetX` so Page 0 lands at `maxOffsetX` when `isVerticalMode`), `completeChapterTransition()` (reversed slide shifts when `isVerticalMode`), `syncMetricsFromScrollOffset()` (pass `isRTL: isVerticalMode` in paged; `(maxX - curX) / maxX` in vertical scroll), and `UIScrollViewDelegate` (`scrollViewWillBeginDragging`, `scrollViewWillEndDragging` passing `isRTL: isVerticalMode`).
7. Cancel `japaneseDetectionTask` in `cleanup()`.

- [ ] **Step 3: Update `BookReaderView.swift`**

Wire the SwiftUI controls per Spec §6:
1. Update `BookReaderView.init` initial `BookReaderSnapshot` to compute `initialJapanese = archive.metadataJapaneseHint ?? false`, `initialVertical = initialPreferences.writingDirection.resolvesToVertical(isJapanese: initialJapanese, isOPFRTL: archive.metadata.pageProgressionDirection == .rtl)`, passing `isRTL: initialVertical, isVertical: initialVertical, isJapanese: initialJapanese`.
2. In `body`: when `usesSidePanel && showSearchPanel`, dock `dockedSearchPanel` on the leading (left) edge when `bridge.snapshot.isVertical` (with divider on trailing edge and `.transition(.move(edge: .leading))`), and on the trailing (right) edge otherwise.
3. In `bottomHUD`: apply `.environment(\.layoutDirection, bridge.snapshot.isRTL ? .rightToLeft : .leftToRight)` to the chapter-buttons + `Slider` `HStack` so scrubbing and chapter arrows run right-to-left in vertical mode.
4. In `BookAppearanceSheet`: pass `isJapaneseBook: bridge.snapshot.isJapanese`; add `Toggle("Show Furigana", isOn: $preferences.showFurigana)` in the Typography section; add segmented `Picker("Writing Direction", selection: $preferences.writingDirection)` (`Auto`, `Horizontal`, `Vertical`) in the Page Turns & Layout section when `isJapaneseBook` is `true` (keeping `Two Columns on Wide Screens` enabled in vertical paged mode).

- [ ] **Step 4: Run full SwiftPM unit test suite and iOS Simulator build**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku \
  -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build
```
Expected: All SwiftPM tests PASS with 0 failures, and `** BUILD SUCCEEDED **` on iPad Pro 13-inch (M5) Simulator with zero warnings/errors in modified files.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/EPUBURLSchemeHandler.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderViewController.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift
git commit -m "feat(ios): wire vertical Japanese layout, RTL navigation, and furigana controls"
```
