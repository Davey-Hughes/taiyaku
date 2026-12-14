# iOS EPUB Vertical Japanese & Furigana Controls — Design

**Status:** Approved (2026-12-13).
**Scope:** Native iOS/iPadOS EPUB reader (`clients/ios/Packages/TaiyakuKit`).

## Why

Japanese books and light novels are traditionally typeset top-to-bottom, right-to-left (`tategaki`), with furigana (`<rt>`) beside kanji and 1–2 digit numbers set upright across the vertical line (`tate-chu-yoko`). Taiyaku's web reader already supports vertical Japanese reading, and Taiyaku's native iOS EPUB reader (`TaiyakuKit`) currently renders horizontal-only layouts, hardcodes LTR tap/swipe/transition axes, and provides no furigana toggle. Adding first-class vertical Japanese layout, RTL progression, and furigana controls brings the iOS EPUB reader up to parity with web and native Japanese ebook expectations.

## Goals

1. **Vertical writing mode (`writing-mode: vertical-rl` + `text-orientation: mixed`)** in both **paged** and **scroll** layouts, including 2-page side-by-side spreads on wide screens (iPad) when `twoColumnOnWideScreens` is enabled.
2. **Auto-vertical activation for RTL Japanese EPUBs with explicit override:** `Writing Direction` preference (`Auto` / `Horizontal` / `Vertical`, default `Auto`), where `Auto` enables vertical mode automatically when the book is Japanese and its OPF spine declares `page-progression-direction="rtl"`.
3. **Full RTL progression when vertical mode is active:** Tap zones (left = next, right = previous), horizontal swipe paging, chapter slide transitions, hardware keyboard arrow keys (`←` = next, `→` = previous), and the bottom HUD scrubber + chapter step buttons.
4. **Furigana / ruby controls:** Live `Show Furigana` toggle (default on) that cleanly hides `<rt>` and `<rp>` in both horizontal and vertical modes, plus non-selectable ruby readings (`user-select: none`) and tight ruby line-height.
5. **Upright 1–2 digit numbers (`tate-chu-yoko`):** Combine standalone 1–2 ASCII digit runs with `text-combine-upright: all` in vertical mode without shifting underlying visible text or search match offsets.
6. **Anchor & search-highlight preservation:** Toggling vertical mode, toggling furigana, changing typography/margins, opening/closing the docked search panel, or rotating the device must preserve the reader's current place and keep active search highlights working.

## Non-Goals

- Backend Rust OPF `page-progression-direction` extraction and web auto-vertical defaults (tracked separately in `~/.local/state/agents/taiyaku/web-auto-vertical/handoff.md`).
- Vertical text for non-Japanese books (Chinese/Korean vertical support is out of scope).
- Per-book writing-direction persistence overrides (the preference lives in global `BookReaderPreferences`, where `Auto` already adapts per book from its language and OPF metadata).
- Side-by-side bilingual compare or interlinear layouts on iOS.
- Publisher-color/font redesign beyond vertical typography and ruby/tate-chu-yoko support.

## Anti-Goals

- **Search offsets drifting or breaking:** Wrapping upright digits or toggling furigana must never alter `EPUBSearchText` offsets or break `highlightSearchMatch` / `clearSearchHighlight`.
- **24px page-snap drift in vertical paged mode:** `UIScrollView.isPagingEnabled` snaps to multiples of `bounds.width` from `x = 0`; letting WebKit drop trailing left padding (`pages * W - margin`) would misalign every page except Page 0.
- **Publisher `writing-mode: vertical-rl` breaking horizontal mode:** Forcing `Horizontal` must explicitly override publisher stylesheets back to `horizontal-tb`.
- **Blank-frame flash or lost reading position on toggles/chapter turns:** Preserve the double-`rAF` snapshot-gated reveal pattern and DOM anchor capture/restore across style changes.
- **Breaking existing saved `BookReaderPreferences`:** All new `Codable` properties must decode with `decodeIfPresent` and safe defaults.
- **Breaking macOS `swift test`:** All UIKit/WebKit code stays behind `#if canImport(UIKit)`, with pure-Swift and `JavaScriptCore`-backed unit tests running on macOS.

## Constraints

- **Deployment target:** iOS 17.0+, Swift 6.0, `TaiyakuKit` SwiftPM package (`clients/ios/Packages/TaiyakuKit`).
- **Liquid Glass UI rules (`clients/ios/README.md`):** Use `TaiyakuDesign` primitives, no nested glass-on-glass, native grouped `List` rows inside `BookAppearanceSheet`.
- **Zero binary images in git.**
- **Empirical WebKit behavior (verified via throwaway iPad Pro 13-inch M5 Simulator spike at `1024×768`):**
  1. `CSS.supports('-webkit-column-axis', 'horizontal')` is `true` in iOS `WKWebView`.
  2. Without `-webkit-column-axis`, `writing-mode: vertical-rl` multi-column stacks pages vertically downward (`contentSize = 1024×4564`).
  3. With `-webkit-column-axis: horizontal` + `column-count: 1`, columns flow horizontally right-to-left (`UIScrollView.contentOffset.x` runs `maxX → 0`, DOM `window.scrollX` runs `0 → -maxX`).
  4. WebKit omits trailing left margin padding (`6120px` instead of `6144px` for 6×1024px; `2536px` for a 5-column 2-col spread). Placing a 1px invisible sentinel on `document.documentElement` (`position: relative`) at `left: -(pages - 1) * W` snaps `scrollWidth` and `UIScrollView.contentSize.width` to `pages * W` to the exact pixel (`6144px` for 1-col, `3072px` for odd-column 2-col spread), keeping native `UIScrollView.isPagingEnabled` pixel-aligned on every page.
  5. Vertical scroll mode must NOT set `overflow-x: auto` on `html` (which traps scrolling inside `html` and collapses `UIScrollView.contentSize`); omitting `overflow-x: auto` gives native horizontal `WKWebView.scrollView` scrolling (`5148×768`).
  6. `text-combine-upright: all` renders upright (`21×20px` at `20px` font). Hiding `<rt>` with `display: none` collapses ruby gutter (`107px → 102px` per vertical paragraph); `visibility: hidden` keeps `107px`.

## Approaches

### 1. Horizontal RTL Paging via `-webkit-column-axis: horizontal` + Left-Edge Sentinel (Chosen)

- **Paged vertical:** `writing-mode: vertical-rl`, `-webkit-column-axis: horizontal`, `column-count: 1` (body width `W` for 1-column, `W / 2` for 2-column spread when `twoColumnOnWideScreens` and `W >= 760`), `column-gap: 2 * margin`, plus an invisible 1px sentinel on `documentElement` at `left: -(pages - 1) * W` so `contentSize.width == pages * W` exactly.
- **Scroll vertical:** `writing-mode: vertical-rl` with `height: H`, no `overflow-x: auto` on `html`, giving native horizontal right-to-left `UIScrollView` scrolling.
- **Trade-offs:** Relies on WebKit's `-webkit-column-axis: horizontal` (verified on iOS `WKWebView` and already used by Taiyaku web's Safari spread path). Delivers authentic right-to-left horizontal swiping, native 120Hz `UIScrollView.isPagingEnabled`, and true side-by-side 2-page Japanese spreads on iPad.

### 2. Standard Vertical-Stacking CSS Multicol (Rejected)

- **Paged vertical:** `writing-mode: vertical-rl` without `-webkit-column-axis`, stacking pages downward along `scrollTop` / vertical `UIScrollView` paging.
- **Trade-offs:** Avoids `-webkit-column-axis`, but vertical swipe-to-turn feels unnatural for Japanese books on iOS and prevents side-by-side 2-page iPad spreads.

## The Design

### 1. Models & Preferences (`CoreModels/BookReaderPreferences.swift`)

- Add `BookWritingDirection: String, Sendable, Hashable, Codable, CaseIterable, Identifiable`:
  - `case auto` (`displayName`: `"Auto"`)
  - `case horizontal` (`displayName`: `"Horizontal"`)
  - `case vertical` (`displayName`: `"Vertical"`)
- Add to `BookReaderPreferences`:
  - `public var writingDirection: BookWritingDirection` (default `.auto`)
  - `public var showFurigana: Bool` (default `true`)
- Update `BookReaderPreferences.init(from:)` to decode both via `decodeIfPresent` with defaults `.auto` and `true`.
- Keep `BookReaderPreferences.default` with `writingDirection: .auto` and `showFurigana: true`.

### 2. Japanese Book Detection (`ArchiveReader`)

- Add a pure-Swift detector (`EPUBJapaneseDetector`) matching Taiyaku web's settled rule (`web/src/bookSearch.ts`):
  1. Inspect `metadata.language`: trim whitespace, lowercase, take first subtag split on `-` or `_`.
  2. If non-empty and not `"und"`: return `tag == "ja" || tag == "jpn"`. (So `"ja"`, `"ja-JP"`, `"jpn"` -> `true`; `"en"`, `"zh"`, `"jav"`, `"jam"` -> `false`.)
  3. If missing, empty, or `"und"`: return `nil` from the synchronous metadata check and fall back to text sampling.
  4. Text heuristic over visible text (using `EPUBSearchText.extractVisibleText(from:)` so `<rt>`, `<rp>`, `<script>`, `<style>`, `<head>` are excluded): scan linear spine HTML/XHTML items in order until collecting up to 4,000 Unicode letters (or scanning up to the first 5 HTML/XHTML spine items, skipping cover/image spine entries). Count letters (`Character.isLetter`), kana (Hiragana `U+3040...U+309F`, Katakana `U+30A0...U+30FF`, Katakana Phonetic Extensions `U+31F0...U+31FF`, Halfwidth Katakana `U+FF66...U+FF9D`), and kanji (CJK Unified Ideographs `U+4E00...U+9FFF`, Extension A `U+3400...U+4DBF`, Compatibility Ideographs `U+F900...U+FAFF`, Extensions B–G `U+20000...U+323AF`). Return `kana > 0 && (kana + kanji) * 2 > letters`.
- Expose on `EPUBArchive`:
  - `public nonisolated var metadataJapaneseHint: Bool?` (synchronous fast path from `metadata.language`, returning `true`, `false`, or `nil` when sampling is needed).
  - `public func detectIsJapanese() async -> Bool` (returns `metadataJapaneseHint` immediately if non-nil; otherwise runs the spine text heuristic).
- **Effective layout resolution** (pure helper, `BookWritingDirection.resolvesToVertical(isJapanese:prefersVertical:)`):
  - `.horizontal` -> `false`
  - `.vertical` -> `isJapanese` (non-Japanese stays horizontal)
  - `.auto` -> `isJapanese && prefersVertical`, where `prefersVertical` is `true` when OPF declares `page-progression-direction="rtl"`, `<meta name/property="primary-writing-mode">` = `vertical-rl`, or (when OPF omits progression) publisher CSS/HTML declares document-level `vertical-rl`; explicit `page-progression-direction="ltr"` always resolves to `false`.
- **Effective RTL progression:** `isRTL == isVerticalMode`.
  - When `isVerticalMode == true`, physical column/scroll layout runs right-to-left (`maxX → 0`), so tap zones, swipe boundaries, transitions, arrows, and scrubber run RTL.
  - When `isVerticalMode == false` (including when the user chooses `Horizontal` on a Japanese RTL EPUB), physical layout runs left-to-right (`0 → maxX`), so all controls run LTR and never fight the scroll axis.

### 3. Stylesheet & DOM Typography (`ReaderEngine/BookThemeCSSGenerator.swift`)

- Extend `makeCSS(preferences:metrics:isVertical: Bool = false)`:
  - **Horizontal mode (`isVertical == false`):**
    - Explicitly set `writing-mode: horizontal-tb !important; -webkit-writing-mode: horizontal-tb !important;` on `html, body` so publisher `vertical-rl` stylesheets cleanly reflow to horizontal when the user selects `Horizontal`.
    - Keep existing horizontal paged & scroll layout rules, updating `hr` to logical `border-block-start` and preserving all existing color/font/alignment/search-hit rules.
  - **Vertical Paged mode (`isVertical == true, layoutMode == .paged`):**
    - `columns = columnCount(for: preferences, viewportWidth: metrics.width)` (`2` when `twoColumnOnWideScreens && width >= 760`, else `1`).
    - `bodyWidth = columns == 2 ? (metrics.width / 2.0) : metrics.width`, `colGap = margin * 2.0`.
    - `html`: `writing-mode: vertical-rl !important; -webkit-writing-mode: vertical-rl !important; text-orientation: mixed !important; -webkit-text-orientation: mixed !important; height: Hpx !important; width: Wpx !important; margin: 0 !important; padding: 0 !important; overflow-y: hidden !important; position: relative !important; -webkit-text-size-adjust: none !important;`.
    - `body`: `writing-mode: vertical-rl !important; -webkit-writing-mode: vertical-rl !important; box-sizing: border-box !important; margin: 0 !important; padding: topPad margin bottomPad margin !important; height: Hpx !important; width: bodyWidth px !important; -webkit-column-axis: horizontal !important; column-count: 1 !important; -webkit-column-count: 1 !important; column-gap: colGap px !important; -webkit-column-gap: colGap px !important; column-fill: auto !important; overflow-wrap: break-word !important; word-wrap: break-word !important;`.
    - Media (`img, svg, figure, video`): `max-block-size: maxMediaWidth px !important;` (`bodyWidth - 2*margin`), `max-inline-size: maxMediaHeight px !important;` (`H - topPad - bottomPad - 16`), `width: auto !important; height: auto !important; object-fit: contain !important; break-inside: avoid !important; -webkit-column-break-inside: avoid !important;`.
    - `.taiyaku-spine-media`: sized cleanly within `(maxMediaWidth, maxMediaHeight)` so cover/illustration spine items never overflow a vertical page.
  - **Vertical Scroll mode (`isVertical == true, layoutMode == .scroll`):**
    - `html`: `writing-mode: vertical-rl !important; -webkit-writing-mode: vertical-rl !important; text-orientation: mixed !important; -webkit-text-orientation: mixed !important; height: Hpx !important; margin: 0 !important; padding: 0 !important; overflow-y: hidden !important; -webkit-text-size-adjust: none !important;` (deliberately no `overflow-x: auto` on `html`).
    - `body`: `writing-mode: vertical-rl !important; -webkit-writing-mode: vertical-rl !important; box-sizing: border-box !important; margin: 0 !important; padding: topPad margin bottomPad margin !important; height: Hpx !important; width: auto !important; max-width: none !important; column-width: auto !important; -webkit-column-width: auto !important; column-count: auto !important; -webkit-column-count: auto !important; overflow-wrap: break-word !important; word-wrap: break-word !important;`.
    - Media (`img, svg, figure, video`): `max-inline-size: maxMediaHeight px !important; max-block-size: 100% !important; width: auto !important; height: auto !important; object-fit: contain !important;`.
  - **Ruby / Furigana CSS (both horizontal and vertical):**
    - Always: `ruby rt { line-height: 1.0 !important; -webkit-user-select: none !important; user-select: none !important; }`.
    - When `!preferences.showFurigana`: `ruby rt, ruby rp { display: none !important; }`.
  - **Upright 1–2 digit CSS:**
    - `.taiyaku-upright { text-combine-upright: all !important; -webkit-text-combine: horizontal !important; }`
  - **Logical borders/dividers:**
    - `hr { border: 0 !important; border-block-start: 1px solid <subtleSurfaceHex> !important; }`
  - **Alignment in vertical mode:**
    - `.leading` uses `text-align: start !important;` (top-aligned in vertical, left-aligned in horizontal) and `.justified` uses `text-align: justify !important;`. Both already use CSS logical values.

### 4. JS Bridge Axis Helper & Tate-Chu-Yoko (`BookThemeCSSGenerator.makeBridgeScript`)

- Extend `makeBridgeScript(viewportWidth: Double, viewportHeight: Double = 800, isPaged: Bool, isVertical: Bool = false)` and `applyStyle(cssText, viewportWidth, viewportHeight, isPaged, isVertical)`.
- **Single axis helper** inside `window.__taiyakuReader` used by `syncPagedWidth`, `computeMetrics`, `captureAnchor`, `restoreAnchor`, `scrollToProgress`, `scrollToFragment`, and `highlightSearchMatch`:
  - `horizontal + paged`: reading offset = `Math.max(0, scrollX)`, `scrollToOffset(d)` -> `window.scrollTo(d, 0)`, `elementStart(rect)` -> `rect.left + scrollX`, page stride = `W`, `syncPagedWidth` uses `#taiyaku-col-pad` (LTR odd 2-col balance).
  - `horizontal + scroll`: reading offset = `Math.max(0, scrollY)`, `scrollToOffset(d)` -> `window.scrollTo(0, d)`, `elementStart(rect)` -> `rect.top + scrollY`, max scroll = `scrollHeight - H`.
  - `vertical + paged`: reading offset = `Math.max(0, -scrollX)`, `scrollToOffset(d)` -> `window.scrollTo(-d, 0)`, `elementStart(rect)` -> `W - rect.right - scrollX`, page stride = `W`, `syncPagedWidth` removes `#taiyaku-col-pad` and `#taiyaku-rtl-end`, computes `pages = Math.max(1, Math.ceil((sw - 2) / W))`, and when `pages > 1` appends `#taiyaku-rtl-end` on `document.documentElement` (`position: absolute; top: 0; left: -(pages - 1) * W + 'px'; width: 1px; height: 1px; pointer-events: none; visibility: hidden;`) so `scrollWidth === pages * W`.
  - `vertical + scroll`: reading offset = `Math.max(0, -scrollX)`, `scrollToOffset(d)` -> `window.scrollTo(-Math.max(0, Math.min(maxScrollX, d)), 0)`, `elementStart(rect)` -> `W - rect.right - scrollX`, max scroll = `Math.max(0, scrollWidth - W)`.
  - `isRectVisible(rect)`: `rect.right > 4 && rect.left < W - 4` for horizontal-paged, vertical-paged, and vertical-scroll; `rect.bottom > 4 && rect.top < H` for horizontal-scroll.
  - `anchorScore(rect)`:
    - vertical-paged: `Math.abs(W - rect.right) + Math.max(0, rect.top) * 0.1`
    - vertical-scroll: `Math.abs(W - rect.right)`
    - horizontal-paged: `Math.abs(rect.left) + Math.max(0, rect.top) * 0.1`
    - horizontal-scroll: `Math.abs(rect.top)`
  - Anchor / fragment / search-hit scroll targets in vertical scroll use `scrollToOffset(Math.max(0, start - 48))` (anchor/fragment) and `scrollToOffset(Math.max(0, start - W * 0.3))` (search hit).
- **Tate-chu-yoko (`applyUprightNumbers()` / `clearUprightNumbers()`):**
  - Run `applyUprightNumbers()` during `notifyReady()` when `state.isVertical` is true, and during `applyStyle()` (calling `clearUprightNumbers()` first, then `applyUprightNumbers()` only when `state.isVertical` is true).
  - Rules:
    - Walk visible text nodes inside `document.body`, skipping ancestors in `{ head, script, style, noscript, svg, rt, rp, pre, code }` and skipping inside `span.taiyaku-upright`, `mark.taiyaku-search-hit`, or elements with existing inline `text-combine-upright` / `-webkit-text-combine`.
    - For each candidate 1–2 ASCII digit run (`[0-9]{1,2}`) inside a text node: check that the character immediately before it (in the same text node or the trailing char of the immediately preceding visible text node within the same block) and immediately after it (same text node or leading char of next visible text node within the same block) is NOT an ASCII or full-width digit (`[0-9\uFF10-\uFF19]`). Also skip if the digit run touches a `<mark>` boundary inside the same number (so a split search highlight draws digits stacked, matching web).
    - Wrap each matched run in `<span class="taiyaku-upright">…</span>`.
    - `clearUprightNumbers()` unwraps every `span.taiyaku-upright` and normalizes parent nodes.
  - **Search highlight integration:**
    - `highlightSearchMatch()` calls `clearSearchHighlight()` and `clearUprightNumbers()` before collecting visible text and inserting `<mark class="taiyaku-search-hit">`, then calls `applyUprightNumbers()` when `state.isVertical` is true (skipping inside `<mark>` and any digit adjacent to a `<mark>` digit), then scrolls to `firstMark` using the axis helper.
    - `clearSearchHighlight()` unwraps `<mark>` and, when `state.isVertical` is true, re-runs `applyUprightNumbers()` so numbers that were previously split by a match return to upright rendering.
    - Ensure `searchNodeAncestorState` skips `#taiyaku-rtl-end` just like `#taiyaku-col-pad`.

### 5. UIKit Navigation, Boundaries & Transitions (`BookChapterBoundaryDetector.swift`, `BookReaderViewController.swift`, `EPUBURLSchemeHandler.swift`)

- **`BookChapterBoundaryDetector`:**
  - Add `isRTL: Bool = false` to `pageIndex(...)` and `resolveEndDragging(...)`.
  - When `isRTL == true`: mirror coordinates around `actualMaxOffsetX = max(0, safeContentWidth - safeWidth)`: `effectiveOffset = actualMaxOffsetX - safeOffsetX`, `effectiveTarget = actualMaxOffsetX - safeTargetX`, `effectiveVelocity = -safeVelocityX`. Run the exact same page-index and boundary threshold logic.
  - Add pure helper `contentOffsetX(forPage:viewportWidth:contentWidth:pageCount:isRTL:) -> Double`:
    - `isRTL == false`: `Double(clampedPage) * safeWidth`
    - `isRTL == true`: `max(0.0, actualMaxOffsetX - Double(clampedPage) * safeWidth)`
- **`EPUBURLSchemeHandler`:**
  - Store `isVertical: Bool` alongside `preferences` and `metrics` (updatable via `update(...)`), passing `isVertical` into `BookThemeCSSGenerator.makeCSS` and `makeBridgeScript` so initial chapter loads render vertically with zero FOUC.
- **`BookReaderViewController`:**
  - Initialize `isJapaneseBook = archive.metadataJapaneseHint ?? false`. If `metadataJapaneseHint == nil`, kick off an async `Task` calling `await archive.detectIsJapanese()`; if it resolves to `true` (and the same archive is still active), update `isJapaneseBook = true`, update `schemeHandler`, reconfigure scroll view, and apply vertical mode live if `isVerticalMode` flipped (also on `switchArchive`).
  - Expose `isVertical: Bool` and `isJapanese: Bool` on `BookReaderSnapshot` (and set `isRTL: isVerticalMode`).
  - `configureScrollViewMode()`:
    - Paged (horizontal or vertical): `isPagingEnabled = true`, `alwaysBounceHorizontal = true`, `alwaysBounceVertical = false`, both scroll indicators hidden.
    - Horizontal scroll: `isPagingEnabled = false`, `alwaysBounceHorizontal = false`, `alwaysBounceVertical = true`, vertical indicator shown.
    - Vertical scroll: `isPagingEnabled = false`, `alwaysBounceHorizontal = true`, `alwaysBounceVertical = false`, horizontal indicator shown.
  - `handleTap(atXFraction:)`: pass `isRTL: isVerticalMode` to `BookTapZoneCalculator.action`.
  - Keyboard arrows: when `isVerticalMode`, `←` -> `turnToNextPage()`, `→` -> `turnToPreviousPage()`; otherwise `→` -> `turnToNextPage()`, `←` -> `turnToPreviousPage()`.
  - `turnToNextPage()` / `turnToPreviousPage()` in scroll mode:
    - When `isVerticalMode`: step `contentOffset.x` by `-(bounds.width - 84)` toward `0` for next (reaching `<= 8` -> `turnToNextChapter()`), and `+(bounds.width - 84)` toward `maxOffsetX` for previous (reaching `>= maxOffsetX - 8` -> `turnToPreviousChapter(landAtEnd: true)`).
  - `moveToPage(_:)` & `jumpWithinCurrentChapter(toProgress:animated:)`: compute target `CGPoint(x: ..., y: 0)` via `BookChapterBoundaryDetector.contentOffsetX(..., isRTL: isVerticalMode)`.
  - `handleChapterReady` fast path (`targetProgress <= 0.0001`): when `isVerticalMode`, set `contentOffset` to `(maxOffsetX, 0)` (or call `scrollToProgress(0)`) instead of `.zero`.
  - `completeChapterTransition()`: when `isVerticalMode`, flip `.forward` slide shift to `+width` (exits right, new chapter enters from left) and `.backward` to `-width`.
  - `syncMetricsFromScrollOffset()`:
    - Paged: pass `isRTL: isVerticalMode` to `BookChapterBoundaryDetector.pageIndex`.
    - Vertical scroll: compute `progress = maxX > 0 ? (maxX - curX) / maxX : 0.0`.
  - `applyPreferences(_:)`:
    - When `writingDirection` or `showFurigana` changes (or any live CSS preference), update `schemeHandler`, update `configureScrollViewMode()`, and call `applyLiveStyleUpdate(metrics:)` gated behind a snapshot + double-`rAF` reveal when `wasVertical != nowVertical` so switching horizontal <-> vertical preserves the exact DOM paragraph/search-hit anchor without any flash.
    - When `layoutMode` changes, keep the existing reload path (which now also passes `isVerticalMode` via `schemeHandler`).

### 6. Appearance & HUD UI (`ReaderEngine/BookReaderView.swift`)

- **Appearance Sheet (`BookAppearanceSheet`):**
  - Pass `isJapaneseBook: Bool` and `isVerticalActive: Bool` into `BookAppearanceSheet`.
  - In **Typography** section:
    - Add `Toggle("Show Furigana", isOn: $preferences.showFurigana)`.
  - In **Page Turns & Layout** section:
    - Add a segmented `Picker("Writing Direction", selection: $preferences.writingDirection)` (`Auto`, `Horizontal`, `Vertical`) when `isJapaneseBook` is `true` (or always visible with a subtle footer/caption note when non-Japanese — keeping it visible only for Japanese books keeps non-Japanese Appearance uncluttered, while `Show Furigana` stays available whenever the user wants it or always in Typography).
    - Keep `Two Columns on Wide Screens` enabled in vertical paged mode (since Approach 1 supports true 2-page vertical spreads on iPad!).
- **Bottom HUD Scrubber:**
  - Apply `.environment(\.layoutDirection, bridge.snapshot.isRTL ? .rightToLeft : .leftToRight)` to the scrubber + chapter-button `HStack` so in vertical mode 0% starts on the right, 100% ends on the left, Previous Chapter sits on the right, and Next Chapter sits on the left.
- **Docked Search Panel on iPad (`usesSidePanel`):**
  - When `bridge.snapshot.isVertical`, dock `dockedSearchPanel` on the **leading (left)** edge (the direction text reads toward, matching web), with its divider on the trailing side and `.transition(.move(edge: .leading))`. Keep it on the trailing (right) edge in horizontal mode.

## Calls Made for the User (May Be Overruled)

- **Furigana hide method:** `ruby rt, ruby rp { display: none !important; }` (reclaims ruby gutter cleanly; anchor preservation keeps place).
- **RTL progression tied to `isVerticalMode`:** Forcing `Horizontal` on a Japanese RTL EPUB switches tap zones, swipes, arrows, transitions, and scrubber to LTR so controls always match physical column order.
- **Visibility of `Writing Direction` picker:** Shown in Appearance when the active book is detected as Japanese (avoids clutter on English/European books where vertical mode has no effect). `Show Furigana` stays in Typography (always accessible, since non-Japanese language-learning EPUBs can also contain `<ruby>`).
- **Docked search panel side in vertical mode:** Docks on the leading (left) edge on iPad, matching web.

## Left to the Builder

- Exact Swift helper/file naming for `EPUBJapaneseDetector` and unit test organization.
- Exact Appearance sheet section footer copy (e.g. explaining what `Auto` resolved to, if helpful).
- Snapshot fade duration when switching horizontal <-> vertical live (keep consistent with existing 0.16s/0.18s animations).
- Exact synthetic Japanese vertical XHTML test fixtures in `BookThemeCSSGeneratorTests` and `EPUBArchiveTests`.
