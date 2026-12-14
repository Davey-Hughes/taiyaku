# Taiyaku iOS EPUB In-Book Search Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add full-book EPUB text search with CJK/NFKC matching, transient WebKit `<mark>` highlighting, docked iPad side panel / iPhone sheet, and a Liquid Glass floating match stepper to the native iOS EPUB reader.

**Architecture:** `ArchiveReader` owns a pure-Swift visible-text extractor (`EPUBTextExtractor`), query/folding rules (`EPUBSearchQueryRules`), and a session-cached async search actor (`EPUBSearchSession`) producing lightweight full-book locators plus 500-capped chapter-grouped snippets. `ReaderEngine` extends `BookThemeCSSGenerator`'s CSS and `window.__taiyakuReader` JS bridge to locate the `k`-th folded match directly in the loaded chapter's live DOM `Text` nodes, wrap it in transient `<mark class="taiyaku-search-hit">`, and scroll/page to it through `BookReaderViewController` and an adaptive `BookSearchView` + stepper pill in `BookReaderView`.

**Tech Stack:** Swift 6.0 (strict concurrency), SwiftPM (`TaiyakuKit`), Swift Testing (`import Testing`), Foundation (`XMLParser`), UIKit, WebKit (`WKWebView`), SwiftUI, `TaiyakuDesign` (iOS 26 Liquid Glass with iOS 17–18 fallbacks), XcodeGen.

**Spec:** `docs/superpowers/specs/2026-12-13-ios-epub-search-design.md`

## Global Constraints

- Platform floor: iOS 17.0+, universal iPhone + iPad, macOS 14+ for `swift test --package-path clients/ios/Packages/TaiyakuKit`.
- Zero new external dependencies; zero Rust server or `web/` changes; zero SQLite schema changes; zero binary images in git.
- Gate all UIKit/SwiftUI reader views behind `#if canImport(UIKit)` so `swift test` runs cleanly on macOS; keep iOS 26 Liquid Glass APIs inside `TaiyakuDesign` / `#available(iOS 26.0, *)`.
- Follow `clients/ios/README.md` Liquid Glass rules: use `TaiyakuDesign` tokens/modifiers, never nest glass-on-glass, keep iOS 17–18 blurred-material fallbacks.
- Never match inside `<head>`, `<script>`, `<style>`, `<noscript>`, `<svg>`, `<rt>`, or `<rp>`.
- Query threshold: ≥ 2 non-whitespace Unicode scalars, OR ≥ 1 scalar in CJK letter ranges (Han, Hiragana, Katakana, Hangul, Bopomofo; excluding CJK punctuation like `・`, `「`, `」`, `。`, `、`).
- Folding rules: whitespace-collapsed (`\s+` → `" "` outside `<pre>`/`<code>`, whitespace-only direct children of `<ruby>` dropped), NFKC, lowercased, `ß` → `ss`, `ς` → `σ`, `ı` / `i`+`\u{0307}` → `i`, variation selectors (`U+FE00...U+FE0F`, `U+E0100...U+E01EF`) stripped.
- Caps: display up to `500` rich `EPUBSearchMatch` rows (`"500+"` when truncated); retain up to `10_000` lightweight `EPUBSearchLocator` entries for full-book Next/Prev/`⌘G` stepping.
- Compact iPhone `topHUD` uses `36pt` circle buttons with `6pt` spacing; regular iPad `topHUD` retains `40pt` circles with `10pt` spacing.
- iPad Search docks as a `340pt` trailing side panel beside `BookReaderRepresentable` in an `HStack(spacing: 0)` (mutually exclusive with the Appearance side panel).

## Review Focus

1. **Pretty-printed `<ruby>` with newlines and `<rt>`/`<rp>`:** Searching `"漢字"` matches `<ruby>\n  漢<rp>(</rp><rt>かん</rt><rp>)</rp>\n  字<rt>じ</rt>\n</ruby>`, while searching `"かん"` or `"かんじ"` returns zero hits. (Pinned in Tasks 1, 2, 3)
2. **Length-changing Unicode folds (`ß`, `ｶﾞ`, `㈱`) at match edges:** Folded UTF-16 start/end mapping slices complete original clusters without crashing or losing combining marks. (Pinned in Tasks 1, 2)
3. **Malformed HTML5 spine chapters (unclosed `<br>`, `<img>`, named entities `&nbsp;`, `&mdash;`, `&hellip;`):** `XMLParser` failure falls back cleanly to the HTML scanner without dropping the chapter or leaking raw entity text. (Pinned in Task 1)
4. **Cross-chapter search jump racing with chapter loads or style reflow:** Stale `chapterLoadGeneration` callbacks are ignored, `pendingSearchHighlight` takes precedence over `pendingTargetProgress`, and `applyStyle` anchors on an on-screen `mark.taiyaku-search-hit`. (Pinned in Task 3)
5. **Edition switch (`switchArchive`) or rapid query typing:** Cancels any in-flight search task, resets cached `EPUBSearchSession`, clears highlights/stepper state, and never applies stale results from a previous edition or query. (Pinned in Tasks 2, 4)

---

### Task 1: Pure-Swift Query Rules, Folding & XHTML Visible Text Extractor

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBSearchText.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBSearchTextTests.swift`

**Interfaces:**
- Consumes: `Foundation` (`XMLParser`, `String.precomposedStringWithCompatibilityMapping`).
- Produces (`public` in `ArchiveReader`):
  - `public struct EPUBFoldedText: Sendable, Equatable` with `public let original: String`, `public let folded: String`, `public let utf16StartMap: [Int]`, `public let utf16EndMap: [Int]` (one entry per UTF-16 unit of `folded`, mapping back to original UTF-16 start/end bounds), plus `public func originalUTF16Range(forFoldedUTF16Range range: Range<Int>) -> Range<Int>`.
  - `public enum EPUBSearchQueryRules`:
    - `public static func isSearchable(_ rawQuery: String) -> Bool`
    - `public static func normalizeQueryWhitespace(_ rawQuery: String) -> String`
    - `public static func fold(_ text: String) -> EPUBFoldedText`
    - `public static func isCJKLetter(_ scalar: UnicodeScalar) -> Bool`
  - `public enum EPUBTextExtractor`:
    - `public static func isSearchableMediaType(_ mediaType: String) -> Bool`
    - `public static func extractVisibleText(from data: Data, mediaType: String) -> String?`
    - `public static func extractVisibleText(fromHTML html: String) -> String`

- [ ] **Step 1: Write failing unit tests in `EPUBSearchTextTests.swift`**

Cover all query-threshold, folding, offset-mapping, and HTML/XHTML extraction rules:
- `testQuerySearchabilityRules`: `""`, `" "`, `"a"`, `"・"`, `"「"` → `false`; `"ab"`, `"a b"`, `"漢"`, `"あ"`, `"ア"`, `"한"`, `"ㄅ"` → `true`.
- `testFoldingAndUTF16OffsetMapping`: verifies case-folding, NFKC (`ｶﾞ` → `ガ`, `ＡＢ` → `ab`, `㈱` → `(株)`), `ß` → `ss`, `ς` → `σ`, `ı` → `i`, `i\u{0307}` → `i`, variation selector stripping (`\u{FE0E}`, `\u{FE0F}`), and that `originalUTF16Range(forFoldedUTF16Range:)` maps back to exact original cluster bounds for `"Straße"`, `"ｶﾞﾗｽ"`, and `"㈱東京"`.
- `testExtractsVisibleTextSkippingRubyHeadScriptStyleAndSVG`: verifies `<head>`, `<script>`, `<style>`, `<noscript>`, `<svg>`, `<rt>`, `<rp>` text are excluded, pretty-printed `<ruby>\n  漢<rp>(</rp><rt>かん</rt><rp>)</rp>\n  字<rt>じ</rt>\n</ruby>` extracts `"漢字"`, and `isSearchableMediaType` returns `false` for `image/png` / `image/svg+xml` and `true` for `application/xhtml+xml` / `text/html`.
- `testWhitespaceCollapsingBlockBoundariesAndPrePreservation`: verifies `<p>quick\n   brown\tfox</p><p>jumps</p>` extracts `"quick brown fox jumps"` (no word fusion across `<p>`), while `<pre>a   b\nc</pre>` preserves internal spaces/newlines.
- `testMalformedHTML5FallbackAndEntityDecoding`: verifies non-XML HTML with unclosed `<br>`, `<img src="a.jpg">`, comments `<!-- ignored -->`, `&nbsp;`, `&mdash;`, `&hellip;`, `&rsquo;`, `&#8212;`, `&#x3042;` falls back cleanly and extracts decoded visible text without raw entities or tag names.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter EPUBSearchTextTests`
Expected: FAIL to compile (`cannot find 'EPUBSearchQueryRules' in scope`, etc.).

- [ ] **Step 3: Implement `EPUBSearchText.swift`**

Implement `EPUBFoldedText`, `EPUBSearchQueryRules`, and `EPUBTextExtractor` in `clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBSearchText.swift`:
- `fold(_:)`: iterate extended grapheme clusters of `text`, track original UTF-16 `start` and `end` offsets, strip variation selectors (`0xFE00...0xFE0F`, `0xE0100...0xE01EF`), apply NFKC + `lowercased()`, replace `ß`→`ss`, `ς`→`σ`, `ı`→`i`, `i\u{0307}`→`i`, append folded characters and record `(start, end)` for every UTF-16 unit emitted.
- `isCJKLetter(_:)`: check Unicode scalar ranges for Han (`0x3400...0x4DBF`, `0x4E00...0x9FFF`, `0xF900...0xFAFF`, `0x20000...0x2EBEF`, `0x30000...0x323AF`), Hiragana (`0x3041...0x3096`, `0x309F`), Katakana (`0x30A1...0x30FA`, `0x30FD...0x30FF`, `0x31F0...0x31FF`, `0xFF66...0xFF9F`), Hangul (`0x1100...0x11FF`, `0x3130...0x318F`, `0xAC00...0xD7AF`), Bopomofo (`0x3100...0x312F`, `0x31A0...0x31BF`).
- `EPUBTextExtractor`: attempt strict `XMLParser` delegate walking `<body>` (or full document when `<body>` absent); on parse error, run a single-pass deterministic HTML tag/comment/entity scanner with identical skip-element stack (`head`, `script`, `style`, `noscript`, `svg`, `rt`, `rp`), `<ruby>` whitespace-only direct-child drop, `<pre>`/`<code>` whitespace preservation, `\s+` → `" "` collapsing elsewhere, and single-space emission at block boundaries (`p`, `div`, `li`, `h1`–`h6`, `blockquote`, `br`, `tr`, `td`, `th`, `dt`, `dd`, `section`, `article`, `hr`). Decode UTF-8 / UTF-16 / ISO-Latin-1 bytes cleanly.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter EPUBSearchTextTests`
Expected: PASS, 0 warnings.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBSearchText.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBSearchTextTests.swift
git commit -m "Add EPUB visible-text extraction and CJK/NFKC search folding"
```

---

### Task 2: Full-Book `EPUBSearchSession`, Models & Position-Aware Stepping

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBSearchEngine.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBSearchEngineTests.swift`

**Interfaces:**
- Consumes: `EPUBArchive` (`spine`, `resourceData(forPath:)`, `chapterTitle(forSpineIndex:)`), `EPUBSearchQueryRules`, `EPUBTextExtractor`, `EPUBFoldedText` from Task 1.
- Produces (`public` in `ArchiveReader`):
  - `public struct EPUBSearchLocator: Identifiable, Sendable, Equatable, Hashable`:
    - `public let id: String` (`"\(spineIndex):\(occurrenceInChapter)"`)
    - `public let spineIndex: Int`
    - `public let occurrenceInChapter: Int`
    - `public let chapterTitle: String`
    - `public let utf16Start: Int`
    - `public let utf16Length: Int`
    - `public let chapterUTF16Length: Int`
  - `public struct EPUBSearchMatch: Identifiable, Sendable, Equatable`:
    - `public let locator: EPUBSearchLocator`
    - Convenience forwarding properties: `id`, `spineIndex`, `occurrenceInChapter`, `chapterTitle`, `utf16Start`, `utf16Length`
    - `public let snippetPrefix: String`, `public let snippetMatch: String`, `public let snippetSuffix: String`
    - `public let hasLeadingEllipsis: Bool`, `public let hasTrailingEllipsis: Bool`
  - `public struct EPUBSearchChapterGroup: Identifiable, Sendable, Equatable`:
    - `public var id: Int { spineIndex }`
    - `public let spineIndex: Int`, `public let chapterTitle: String`, `public let matches: [EPUBSearchMatch]`
  - `public struct EPUBSearchResults: Sendable, Equatable`:
    - `public static let defaultDisplayLimit = 500`
    - `public static let defaultMaxTotalMatches = 10_000`
    - `public let query: String`
    - `public let groups: [EPUBSearchChapterGroup]`
    - `public let displayedMatches: [EPUBSearchMatch]`
    - `public let allLocators: [EPUBSearchLocator]`
    - `public let totalMatchCount: Int`
    - `public let isTruncated: Bool` (`totalMatchCount > displayedMatches.count`)
    - `public let hitMaxTotalCap: Bool`
    - `public func initialMatchIndex(nearChapter chapterIndex: Int, chapterProgress: Double, backwards: Bool) -> Int?`
    - `public func steppedIndex(from currentIndex: Int?, delta: Int, fallbackChapter: Int, fallbackProgress: Double) -> Int?`
  - `public actor EPUBSearchSession`:
    - `public init(archive: EPUBArchive)`
    - `public func search(query: String, displayLimit: Int = EPUBSearchResults.defaultDisplayLimit, maxTotalMatches: Int = EPUBSearchResults.defaultMaxTotalMatches) async throws -> EPUBSearchResults`
    - `public var cachedChapterCount: Int` (for verifying lazy caching in tests)

- [ ] **Step 1: Write failing unit tests in `EPUBSearchEngineTests.swift`**

Build temporary EPUB fixtures using `ZIPFoundation` (following `EPUBArchiveTests.swift` pattern) and assert:
- `testSearchesMultipleChaptersGroupsByTitleAndSkipsRubyReadings`: multi-chapter EPUB with TOC title on chapter 1, untitled chapter 2 (verifies `"Chapter 2"` fallback), image spine item (skipped), and `<ruby>漢字<rt>かんじ</rt></ruby>` (matches `"漢字"`, 0 matches for `"かんじ"`). Verifies `occurrenceInChapter` increments per chapter (`0, 1, ...`) and non-overlapping advancement (`"aaaa"` searching `"aa"` produces 2 hits, not 3).
- `testSnippetsSliceOriginalTextAcrossLengthChangingFolds`: verifies searching `"strasse"` highlights original `"Straße"` with ~30-char prefix/suffix context and ellipsis flags when truncated; searching `"ガラス"` matches `"ｶﾞﾗｽ"`.
- `testDisplayLimitTruncatesSnippetsWhileRetainingFullBookLocators`: EPUB with 12 matches across 3 chapters queried with `displayLimit: 5, maxTotalMatches: 100` produces `displayedMatches.count == 5`, `allLocators.count == 12`, `totalMatchCount == 12`, `isTruncated == true`, `hitMaxTotalCap == false`, and `maxTotalMatches: 8` caps `allLocators.count == 8` with `hitMaxTotalCap == true`.
- `testSessionCachesExtractedChaptersAndRespectsCancellation`: verifies `cachedChapterCount` populates on first search and stays warm on second search; verifies cancelled `Task` throws `CancellationError` or stops cleanly.
- `testInitialMatchIndexAndSteppedIndexWrapAround`: verifies `initialMatchIndex(nearChapter:chapterProgress:backwards:)` picks the first hit at/after `(chapter, progress - 0.02)`, wraps to `0` past the final hit, picks the last hit before `(chapter, progress + 0.02)` when `backwards: true` (wrapping to `count - 1`), and `steppedIndex` wraps cleanly at both ends.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter EPUBSearchEngineTests`
Expected: FAIL to compile (`cannot find 'EPUBSearchSession' in scope`).

- [ ] **Step 3: Implement `EPUBSearchEngine.swift`**

Implement `EPUBSearchLocator`, `EPUBSearchMatch`, `EPUBSearchChapterGroup`, `EPUBSearchResults`, and `EPUBSearchSession` in `clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBSearchEngine.swift`:
- Normalize query whitespace (`EPUBSearchQueryRules.normalizeQueryWhitespace`) and check `isSearchable`; return empty `EPUBSearchResults` when unsearchable.
- Lazily extract & cache `(visibleText: String, folded: EPUBFoldedText)` per spine index inside the `EPUBSearchSession` actor; call `try Task.checkCancellation()` before each chapter.
- Scan `folded.folded` for non-overlapping occurrences of `foldedQuery.folded`, map each hit's folded UTF-16 range back via `folded.originalUTF16Range`, emit `EPUBSearchLocator` up to `maxTotalMatches` (setting `hitMaxTotalCap = true` if another match exists beyond `maxTotalMatches`), and build `EPUBSearchMatch` with `snippetRadius = 30` characters only while `displayedMatches.count < displayLimit`.
- Clamp `initialMatchIndex` progress with `-0.02` forward tolerance (and `+0.02` backward tolerance) against `Double(locator.utf16Start) / Double(max(1, locator.chapterUTF16Length))`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter EPUBSearchEngineTests`
Expected: PASS, 0 warnings.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ArchiveReader/EPUBSearchEngine.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ArchiveReaderTests/EPUBSearchEngineTests.swift
git commit -m "Add EPUBSearchSession full-book search engine and locators"
```

---

### Task 3: WebKit Transient `<mark>` Highlighting, Reflow Anchoring & Controller Coordination

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookThemeCSSGenerator.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderViewController.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift`

**Interfaces:**
- Consumes: `EPUBSearchLocator` from Task 2; existing `BookThemeCSSGenerator`, `BookReaderViewController` (`backStack`, `loadChapter`, `handleChapterReady`, `revealChapterAfterWebKitPaint`, `applyStyle`).
- Produces:
  - In `BookThemeCSSGenerator`:
    - `public static let searchHitClassName = "taiyaku-search-hit"`
    - Theme-aware `mark.taiyaku-search-hit` CSS rule (preserved under `overridePublisherColors` via `:not(mark.taiyaku-search-hit)`).
    - JS bridge methods on `window.__taiyakuReader`:
      - `clearSearchHighlight()`
      - `highlightSearchMatch(query, occurrenceInChapter, fallbackUTF16Offset)` returning `{ found: boolean, metrics: { pageCount, currentPage, progress, scrollWidth } }`.
      - `captureAnchor()` / `restoreAnchor()` preferring an on-screen `mark.taiyaku-search-hit` when present.
  - In `BookReaderViewController` (`#if canImport(UIKit)`):
    - `public func navigateToSearchLocator(_ locator: EPUBSearchLocator, query: String, recordBackStack: Bool)`
    - `public func clearSearchHighlight()`
    - `public func navigateBackClearingSearch()` (or clearing search highlight inside existing `navigateBack()`) — **Decision:** clear active search highlight inside `navigateBack()`, `switchArchive(...)`, `turnToNextChapter()`, `turnToPreviousChapter(landAtEnd:)`, `navigateToTOCItem(_:)`, and `scrubToBookProgress(_:)`.

- [ ] **Step 1: Write failing tests in `BookThemeCSSGeneratorTests.swift`**

Add tests to `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift`:
- `testCSSIncludesSearchHighlightStyleAndPreservesItUnderPublisherColorOverride`: for every `BookTheme.allCases`, `makeCSS` with `overridePublisherColors: true` and `false` emits `mark.taiyaku-search-hit` with a non-transparent `background-color` and includes `:not(mark.taiyaku-search-hit)` in the publisher color override selector so highlight backgrounds are never wiped out.
- `testBridgeScriptDefinesSearchHighlightAPIsAndValidJavaScript`: asserts `makeBridgeScript` exposes `highlightSearchMatch` and `clearSearchHighlight`, skips `rt`, `rp`, `script`, `style`, `noscript`, `svg`, includes NFKC + `ß`/`ς`/`ı`/variation-selector folding and `parent.normalize()` cleanup, and parses cleanly with zero syntax errors inside `JavaScriptCore.JSContext` (`new Function(script)` check).
- `testBridgeScriptAnchorsOnActiveSearchHitDuringReflow`: asserts `captureAnchor` checks for `mark.taiyaku-search-hit` so live font/theme/width reflow keeps the active search highlight visible.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookThemeCSSGeneratorTests`
Expected: FAIL (missing `mark.taiyaku-search-hit` CSS and JS bridge functions).

- [ ] **Step 3: Implement CSS + JS bridge in `BookThemeCSSGenerator.swift` and coordination in `BookReaderViewController.swift`**

In `BookThemeCSSGenerator.swift`:
- Add `public static let searchHitClassName = "taiyaku-search-hit"`.
- Add light-theme (`rgba(255, 204, 64, 0.45)` / dark text `#1A1A1A`) and dark-theme (`rgba(232, 168, 72, 0.38)` / light text `#FFFFFF`) `mark.taiyaku-search-hit` rules (with `border-radius: 2px; padding: 0;`), and add `:not(mark.taiyaku-search-hit)` to the `body *:not(...)` rule in `overridePublisherColors`.
- In `makeBridgeScript`:
  - Implement `clearSearchHighlight()`: select `mark.taiyaku-search-hit`, move child nodes before each mark, remove mark, call `parent.normalize()` on affected parents.
  - Implement `highlightSearchMatch(query, occurrenceInChapter, fallbackUTF16Offset)`:
    - Call `clearSearchHighlight()`.
    - Walk `document.body` via `document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT)` skipping any node inside `script, style, noscript, svg, rt, rp`, dropping whitespace-only text nodes whose direct parent is `ruby`, preserving whitespace inside `pre, code`, collapsing `\s+` → `" "` elsewhere, and inserting single block-boundary spaces matching Swift's block tag set.
    - Track per-emitted-UTF-16-unit mapping `{ node, start, end }` into the live DOM `Text` nodes.
    - Fold both visible text and normalized query with the identical NFKC + lowercase + `ß`/`ς`/`ı`/variation-selector rules (maintaining folded-to-visible offset map).
    - Find non-overlapping matches; select `matches[occurrenceInChapter]`, or if out-of-range choose the match whose visible start offset is closest to `fallbackUTF16Offset`.
    - Group contiguous DOM `(node, start, end)` slices for the selected match and wrap them in `<mark class="taiyaku-search-hit">` in reverse document order (`node.splitText(...)` + `insertBefore`) so earlier nodes remain valid and inline `<ruby>` / `<a>` wrappers are never broken.
    - Scroll/page to the first `<mark>` rect (`paged`: snap to `floor((absX + 4) / viewportWidth) * viewportWidth`; `scroll`: `max(0, absY - window.innerHeight * 0.3)`), returning `{ found: true, metrics: computeMetrics() }`.
  - Update `captureAnchor()` / `restoreAnchor()`: if a `mark.taiyaku-search-hit` is currently visible in the viewport (or present when `applyStyle` runs), anchor on it first so iPad docked panel open/close and font-size tweaks keep the highlighted hit on screen.

In `BookReaderViewController.swift`:
- Add `private struct PendingSearchHighlight { let query: String; let occurrenceInChapter: Int; let fallbackUTF16Offset: Int }`, `pendingSearchHighlight`, and `activeSearchHighlight`.
- Implement `navigateToSearchLocator(_ locator: EPUBSearchLocator, query: String, recordBackStack: Bool)`:
  - Push pre-search location when `recordBackStack` is `true`.
  - Same chapter & ready: call `applySearchHighlightInCurrentChapter(_:)` (using paged page-flip snapshot gating when moving to a different page in `.paged` mode so there is zero blank flash).
  - Different chapter: set `pendingSearchHighlight`, clear `pendingTargetFragment` / `pendingTargetProgress`, and load `locator.spineIndex` (transition `.fade` or `.instant` per `preferences.pageTransition`).
- In `handleChapterReady`: prioritize `pendingSearchHighlight` before `pendingTargetFragment` / `pendingTargetProgress`, invoke `highlightSearchMatch`, apply returned metrics (checking `chapterLoadGeneration == expectedGeneration`), emit progress, and call `revealChapterAfterWebKitPaint`.
- Implement `clearSearchHighlight()` and invoke it inside `switchArchive(...)`, `navigateBack()`, `turnToNextChapter()`, `turnToPreviousChapter(landAtEnd:)`, `navigateToTOCItem(_:)`, and `scrubToBookProgress(_:)`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookThemeCSSGeneratorTests`
Expected: PASS, 0 warnings.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookThemeCSSGenerator.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderViewController.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookThemeCSSGeneratorTests.swift
git commit -m "Add WebKit transient search highlighting and controller jump coordination"
```

---

### Task 4: Adaptive Liquid Glass Search Panel, Sheet, Stepper Pill & Keyboard Shortcuts

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookSearchView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookSearchStateTests.swift`

**Interfaces:**
- Consumes: `EPUBArchive`, `EPUBSearchSession`, `EPUBSearchResults`, `EPUBSearchLocator`, `EPUBSearchMatch`, `EPUBSearchQueryRules` (Tasks 1–2); `BookReaderViewController.navigateToSearchLocator(_:query:recordBackStack:)` and `clearSearchHighlight()` (Task 3); `TaiyakuDesign` (`TaiyakuTheme`, `TaiyakuChromeMetrics`, `TaiyakuGlassGroup`, `.taiyakuGlassSurface`).
- Produces:
  - Cross-platform (`Sendable` / `@MainActor @Observable`, no UIKit requirement) `BookSearchController` in `BookSearchView.swift`:
    - Manages `query`, `results: EPUBSearchResults?`, `activeMatchIndex: Int?`, `isSearching: Bool`, `hasRecordedBackStackForSession: Bool`, `activeArchiveURL: URL`, debounced cancellable search `Task`.
    - Initializers: `public init(archive: EPUBArchive)` plus a testable `internal init(archiveURL: URL, searchProvider: @escaping @Sendable (String) async throws -> EPUBSearchResults)` (and `updateArchive(archiveURL:searchProvider:)` counterpart) so `ReaderEngineTests` can deterministically test debouncing, cancellation, and edition-switch staleness without `ZIPFoundation` test fixtures or sleep races.
    - Methods: `updateArchive(_ archive: EPUBArchive)` (resets state + cancels in-flight task when URL changes), `scheduleSearch(query:debounceNanoseconds:)`, `runSearchImmediately(query:) async`, `selectMatch(at index: Int) -> (locator: EPUBSearchLocator, query: String, shouldRecordBackStack: Bool)?`, `stepMatch(delta: Int, currentChapter: Int, currentProgress: Double) -> (locator: EPUBSearchLocator, query: String, shouldRecordBackStack: Bool)?`, `clearActiveMatch()`.
    - Computed helpers: `statusText: String`, `stepperLabel: String?`, `hasActiveHighlight: Bool`.
  - `#if canImport(UIKit)` SwiftUI views in `BookSearchView.swift`:
    - `BookSearchPanelView` (used both as docked `340pt` iPad trailing panel and inside iPhone `.sheet`), showing auto-focused search field, clear + close button, status line, chapter-grouped `List` with highlighted bold/accented snippet matches, and active-row indicator.
    - `BookSearchStepperPill` (compact Liquid Glass bottom capsule showing `Back` when `canGoBack`, `Search`, `▲`, `i / N`, `▼`, `✕`).
  - Wired into `BookReaderView.swift`:
    - Top HUD Search circle button (`36pt` / `6pt` spacing on `.compact`, `40pt` / `10pt` on `.regular`, accented while search open or highlight active) + `⌘F` shortcut.
    - iPad docked `HStack(spacing: 0)` placing `BookSearchPanelView` (`width: 340`) beside `BookReaderRepresentable` (mutually exclusive with `showAppearanceSheet`; closing search panel while highlight is active sets `bridge.showHUD = false`).
    - iPhone `.sheet` (`.presentationDetents([.medium, .large])`) where selecting a hit dismisses sheet, sets `bridge.showHUD = false`, and jumps to match so `BookSearchStepperPill` appears immediately.
    - `BookSearchStepperPill` visible when `!bridge.showHUD && !showSearchPanel && searchController.hasActiveHighlight`.
    - `⌘G` / `⇧⌘G` shortcuts whenever `results?.allLocators.isEmpty == false`.
    - Edition switch resets `searchController` via `updateArchive(archive)` and clears highlights.
    - Back button (both top HUD and stepper) calls `bridge.controller?.navigateBack()` and `searchController.clearActiveMatch()`.

- [ ] **Step 1: Write failing unit tests in `BookSearchStateTests.swift`**

Test `BookSearchController` cleanly on macOS (`swift test`) using a real temp EPUB fixture:
- `testStatusTextForEmptyShortNoMatchesExactAndTruncatedCounts`: asserts exact status strings (`"Search this book"`, `"Type at least 2 characters"`, `"No matches found"`, `"1 match"`, `"3 matches"`, `"500+ matches"`).
- `testSelectAndStepMatchesRecordsBackStackOnceAndWraps`: asserts first `selectMatch` or `stepMatch` returns `shouldRecordBackStack == true`, subsequent `stepMatch` calls return `shouldRecordBackStack == false`, stepping wraps from last → 0 and 0 → last, and `clearActiveMatch()` resets `hasRecordedBackStackForSession` so a future jump records Back again.
- `testUpdateArchiveCancelsInFlightSearchAndResetsState`: asserts switching to a new `EPUBArchive` URL clears `query`, `results`, `activeMatchIndex`, and `hasActiveHighlight`, and ignores stale results from an earlier search task.
- `testStepperLabelFormatsActiveIndexAndTotalCount`: asserts `"1 / 12"` formatting and `"1 / 10000+"` when `hitMaxTotalCap` is true.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookSearchStateTests`
Expected: FAIL to compile (`cannot find 'BookSearchController' in scope`).

- [ ] **Step 3: Implement `BookSearchView.swift` and integrate into `BookReaderView.swift`**

- Create `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookSearchView.swift` with cross-platform `BookSearchController` and `#if canImport(UIKit)` `BookSearchPanelView` + `BookSearchStepperPill` using `TaiyakuDesign` primitives (`TaiyakuGlassGroup`, `.taiyakuGlassSurface`, `TaiyakuTheme.accent`, `TaiyakuChromeMetrics`).
- Update `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift`:
  - Update `topHUD` compact button diameter (`36pt` compact / `40pt` regular) and spacing (`6pt` compact / `10pt` regular), adding the Search button with `accessibilityLabel("Search Book")`.
  - Wrap the reader content in `HStack(spacing: 0)` so on iPad (`horizontalSizeClass == .regular`), `showSearchPanel` docks `BookSearchPanelView` (`frame(width: 340)`) cleanly to the trailing edge beside `BookReaderRepresentable` (mutually exclusive with `showAppearanceSheet`).
  - Present `BookSearchPanelView` in a `.sheet` on compact widths (`.presentationDetents([.medium, .large])`).
  - Mount `BookSearchStepperPill` above the bottom safe area when `!bridge.showHUD && !showSearchPanel && searchController.hasActiveHighlight`.
  - Wire `.keyboardShortcut("f", modifiers: .command)` (open search), `.keyboardShortcut("g", modifiers: .command)` (next match), and `.keyboardShortcut("g", modifiers: [.command, .shift])` (previous match) via hidden zero-frame SwiftUI buttons (iOS 17 compatible).
  - Observe `archive.fileURL` / `activeEditionKey` changes via `.onChange` to reset `searchController` cleanly.

- [ ] **Step 4: Run full SwiftPM test suite and Simulator builds**

Run:
```bash
swift test --package-path clients/ios/Packages/TaiyakuKit
xcodegen generate --spec clients/ios/project.yml
xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'generic/platform=iOS Simulator' build
```
Expected: All SwiftPM tests pass with 0 failures and 0 warnings; `xcodebuild` succeeds with 0 errors and 0 warnings in modified targets.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookSearchView.swift \
        clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift \
        clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/BookSearchStateTests.swift
git commit -m "Add Liquid Glass EPUB search panel, sheet, stepper, and shortcuts"
```
