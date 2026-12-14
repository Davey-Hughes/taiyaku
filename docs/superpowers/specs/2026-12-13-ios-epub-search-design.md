# Taiyaku iOS EPUB In-Book Search Design

Date: 2026-12-13
Status: Approved (builder check complete)
Location: `clients/ios/Packages/TaiyakuKit/` (zero Rust server or `web/` changes)

---

## 1. Intent and Why

Add fast, accurate full-book text search to the native iOS/iPadOS EPUB reader (`BookReaderView` / `BookReaderViewController`) so readers can find any character name, word, or phrase across an entire EPUB — whether sourced from `taiyaku serve`, OPDS (Komga/Stump), or a local `.epub` file.

Taiyaku's reader serves both general ebook reading and Japanese language study. Search therefore matches the text-matching rules already settled on Taiyaku web (`docs/superpowers/specs/2026-11-16-book-search-and-vertical-design.md`): NFKC + case-folded substring matching, ignoring `<rt>`/`<rp>` furigana readings, and supporting single-character CJK queries.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **Full-book search across every spine document:** Search all linear and non-linear readable XHTML/HTML spine items in the currently open `EPUBArchive` (skipping purely image/SVG spine items), returning matches in spine reading order.
- **Accurate multilingual & CJK matching:**
  - Case-insensitive, NFKC-normalized substring matching with special folds matching web (`ß` → `ss`, `ς` → `σ`, `ı` / `i` + combining dot above → `i`, stripping Unicode variation selectors `U+FE00...U+FE0F` and `U+E0100...U+E01EF`, collapsing half-width kana + dakuten/handakuten via NFKC).
  - Never match text inside `<rt>`, `<rp>`, `<head>`, `<script>`, `<style>`, `<noscript>`, `<svg>`, or HTML markup/attributes.
  - Minimum query threshold matching web: trigger search once the query has at least **2** non-whitespace Unicode scalar code points, OR at least **1** code point when it contains a CJK script letter (Han, Hiragana, Katakana, Hangul, or Bopomofo), so a single kanji searches immediately.
- **Responsive, cancellable search:** Extract plain text per spine item off the main actor, cache the extracted chapter text in memory for the lifetime of the open `EPUBArchive` session, debounce typing, and cooperatively cancel in-flight scans when the query changes or the panel closes.
- **Chapter-grouped results with context snippets:** Group results under their chapter heading (`EPUBArchive.chapterTitle(forSpineIndex:)`, falling back to `"Chapter N"`), show ~30 characters of surrounding context before and after each hit with the matched substring bolded, and show a total match count header capped in display at 500 rows (`"500+"`) while retaining lightweight full-book match locators (up to `10_000` hits) so next/previous stepping reaches matches past 500 in later chapters.
- **Instant jump + transient highlight + Back button:**
  - Tapping a result pushes the reader's current location onto `BookReaderViewController`'s existing `backStack` (activating the **Back** button), switches chapters if needed (preserving double-`rAF` flash-free reveal), scrolls/pages directly to the match in both `.paged` and `.scroll` layouts, and wraps the matched text in a temporary `<mark class="taiyaku-search-hit">` highlight.
  - Provide a compact Liquid Glass floating match stepper (`Back` when `canGoBack`, `Search`, `Prev`, `i / N`, `Next`, `Close`) when stepping through results outside the search panel, plus iPad hardware keyboard shortcuts (`⌘F` to open search; `⌘G` / `⇧⌘G` for next/previous match).
- **Adaptive iPhone & iPad Liquid Glass UX:**
  - Add a magnifying-glass search button to `BookReaderView`'s top HUD (`TaiyakuGlassGroup` + `.taiyakuGlassSurface(in: Circle(), role: .regularChrome, interactive: true)`), sizing compact-width HUD circle buttons to `36pt` with `6pt` spacing so the title capsule stays legible even when `Back` and `Switch Edition` are both shown.
  - On iPad (`horizontalSizeClass == .regular`), dock Search as a `340pt` trailing side panel beside `WKWebView` (shrinking `WKWebView` horizontally so live reflow keeps both columns/matches unoccluded as the reader taps results).
  - On iPhone (`horizontalSizeClass == .compact`), present Search as a sheet with `.presentationDetents([.medium, .large])`; tapping a result dismisses the sheet, hides the full HUD (`bridge.showHUD = false`), jumps to the match, and immediately reveals the compact floating match stepper pill.
- **Pure-Swift testability:** Keep text extraction, folding, offset mapping, snippet construction, and query thresholding in pure Swift inside `ArchiveReader` so `swift test --package-path clients/ios/Packages/TaiyakuKit` exercises all edge cases on macOS without booting a Simulator.

### Non-Goals
- **Cross-edition search across undownloaded editions:** Unlike web (where the server sends all editions' text JSON in one payload), iOS opens one `EPUBArchive` file at a time. Searching other editions would require downloading or streaming every sibling EPUB and is deferred.
- **Persistent SQLite FTS5 indexing or cross-book library search:** Single-book in-memory session caching avoids schema migrations, disk bloat, and FTS tokenization mismatches for CJK substrings.
- **Search syntax options:** No regex, whole-word, or case-sensitive switches.
- **Persisting highlights as bookmarks or notes:** Search highlights are strictly transient and never written to SQLite or synced to `taiyaku serve`.
- **Vertical Japanese (`vertical-rl`) scroll-axis math:** Deferred to the dedicated vertical-writing lane (`ios-epub-vertical`), which will extend the shared JS bridge axis helper.

### Anti-Goals (Failure Conditions)
- **Matching furigana readings (`<rt>`) or HTML markup:** Searching for a kana reading inside `<rt>` or an attribute name must produce zero hits.
- **Offset drift between Swift scan and WebKit DOM highlighting:** Naive regex stripping in Swift paired with raw character offsets in `WKWebView` drifts whenever EPUB XHTML contains HTML entities, whitespace normalization, or malformed tags. Swift and WebKit must never land on the wrong word or highlight shifted characters.
- **Mutating EPUB DOM permanently or breaking `<ruby>` / `<a>` layout:** Wrapping a match in `<mark>` must split only `Text` nodes, stay inside existing inline elements (`<a>`, `<ruby>`), and cleanly unwrap/normalize all `<mark>` spans when stepping to another match or closing search.
- **Blocking the main thread on large EPUBs:** Extracting ZIP entries and scanning XHTML must run asynchronously off `@MainActor`.
- **Breaking iOS 17–18 or macOS `swift test` builds:** All iOS 26 Liquid Glass APIs stay behind `TaiyakuDesign` / `#available(iOS 26.0, *)` and UIKit views behind `#if canImport(UIKit)`.

---

## 3. Constraints

- **Platform floor:** iOS 17.0+, universal iPhone + iPad, macOS 14+ for `swift test` in `TaiyakuKit`.
- **Zero new external dependencies:** Use Foundation (`XMLParser`, `String.precomposedStringWithCompatibilityMapping`, `UnicodeScalar`), SwiftUI, UIKit, WebKit, and existing `TaiyakuDesign` / `ZIPFoundation`.
- **Zero Rust server or `web/` changes.**
- **Zero binary images in git.**
- **Design system:** Follow `clients/ios/README.md` Liquid Glass rules (use `TaiyakuDesign` tokens/modifiers, never nest glass-on-glass, keep iOS 17–18 blurred-material fallbacks).

---

## 4. Approaches Considered

### Approach 1: On-Demand Swift Spine Scan + Per-Session Memory Cache + Occurrence-Matched Transient DOM Highlight (Selected)
- Pure-Swift `EPUBSearchIndex` / `EPUBSearchEngine` in `ArchiveReader` extracts visible plain text per spine item (skipping `<rt>`, `<rp>`, `<head>`, `<script>`, `<style>`, `<noscript>`, `<svg>`), caches the extracted chapters in memory for the open `EPUBArchive`, and runs folded substring matching with chapter-grouped snippets.
- Each `EPUBSearchMatch` records `(spineIndex, occurrenceInChapter, utf16Range, snippet, chapterTitle)`.
- When jumping to a match in `WKWebView`, the JS bridge runs the identical small folded scan over the *single currently loaded chapter's* visible DOM `Text` nodes to locate the `occurrenceInChapter`-th match (with a UTF-16 offset fallback if an unusual HTML repair shifts counts), wraps its `Text`-node subranges in `<mark class="taiyaku-search-hit">`, and scrolls/pages to the first mark rect.
- **Trade-off:** Decompresses and parses spine XHTML once on the first search of an open session, in exchange for zero SQLite schema churn, exact CJK + Latin substring semantics, zero Swift↔WebKit offset drift, and fast pure-Swift unit tests.

### Approach 2: Persistent SQLite FTS5 Index Populated on Download/Open (Rejected)
- Extract and store chapter text in a new SQLite FTS5 virtual table on download or first open.
- **Trade-off:** Avoids re-reading the ZIP across sessions, but adds a schema migration, disk usage, cache eviction complexity, and FTS5 tokenizer quirks for 1-character kanji and arbitrary CJK substrings without meaningful benefit for single-book search.

### Approach 3: `WKWebView.find(_:)` / Active-Chapter-Only JS Search (Rejected)
- Delegate search directly to WebKit's built-in find API.
- **Trade-off:** Minimal code, but can only search the single loaded spine chapter and cannot list chapter-grouped hits across the rest of the book.

---

## 5. Architecture & Detailed Design

### 5.1 Pure-Swift Search Engine (`ArchiveReader`)

Add `EPUBSearchEngine.swift` (and supporting types) in `Sources/ArchiveReader/`:

- **Data types (`Sendable`, `Equatable`, `Hashable`):**
  - `EPUBSearchQueryRules`:
    - `isSearchable(_ rawQuery: String) -> Bool`: trims nothing from the query for matching except checking whether the query contains ≥ 2 non-whitespace Unicode scalars, or ≥ 1 scalar in CJK letter ranges (CJK Unified Ideographs + Extensions A–F + Compatibility, Hiragana, Katakana + Phonetic Extensions, Hangul Syllables/Jamo, Bopomofo; excluding CJK punctuation such as `・`, `「`, `」`, `。`, `、`).
    - `fold(_ text: String) -> (folded: String, utf16StartMap: [Int])`:
      - Iterates over extended grapheme clusters (or base + combining marks so half-width kana + voiced mark like `ｶﾞ` folds together to `ガ`).
      - Applies NFKC (`precomposedStringWithCompatibilityMapping`), lowercasing (`lowercased()`), then special folds matching web: `ß` → `ss`, `ς` → `σ`, `ı` → `i`, `i` + `\u{0307}` → `i`, and strips variation selectors (`U+FE00...U+FE0F`, `U+E0100...U+E01EF`).
      - Records a parallel map from each folded UTF-16 code unit back to the original UTF-16 offset where its cluster started (and cluster end for match-end expansion), so highlighted snippet ranges always slice the *original* visible text accurately even when folding changes string length (`㈱`, `ß`, `ｶﾞ`).
  - `EPUBSearchLocator` (`Identifiable`, `Sendable`, `Equatable`, `Hashable`):
    - Lightweight match target stored for every hit across the book (up to `maxTotalMatches = 10_000`) so Next/Prev/`⌘G` stepping works past the 500-row list cap:
    - `id: String` (stable composite of `spineIndex` + `occurrenceInChapter`)
    - `spineIndex: Int`
    - `occurrenceInChapter: Int` (0-based index of this match within its spine chapter)
    - `chapterTitle: String`
    - `utf16Start: Int`, `utf16Length: Int` (range in normalized chapter plain text)
    - `chapterUTF16Length: Int` (total normalized UTF-16 length of that chapter, used for progress-relative initial stepping)
  - `EPUBSearchMatch` (`Identifiable`, `Sendable`, `Equatable`):
    - Rich list row built for the first `displayLimit = 500` hits:
    - `locator: EPUBSearchLocator` (and convenience forwarding properties `id`, `spineIndex`, `occurrenceInChapter`, `chapterTitle`, `utf16Start`, `utf16Length`)
    - `snippetPrefix: String`, `snippetMatch: String`, `snippetSuffix: String` (~30 characters before and after, with leading/trailing ellipsis flags when truncated mid-sentence).
  - `EPUBSearchChapterGroup` (`Identifiable`, `Sendable`, `Equatable`):
    - `id: Int` (`spineIndex`)
    - `spineIndex: Int`
    - `chapterTitle: String`
    - `matches: [EPUBSearchMatch]`
  - `EPUBSearchResults` (`Sendable`, `Equatable`):
    - `query: String`
    - `groups: [EPUBSearchChapterGroup]` (built from the first `displayLimit = 500` matches)
    - `displayedMatches: [EPUBSearchMatch]` (flattened in reading order, capped at `displayLimit = 500`)
    - `allLocators: [EPUBSearchLocator]` (every match in reading order across the full book, capped at `maxTotalMatches = 10_000`)
    - `totalMatchCount: Int` (`allLocators.count`)
    - `isTruncated: Bool` (`totalMatchCount > displayLimit`)
    - `initialMatchIndex(nearChapter chapterIndex: Int, chapterProgress: Double, backwards: Bool) -> Int?`: pure-Swift helper selecting the first match at or after `(chapterIndex, chapterProgress)` (with a `-0.02` tolerance in the current chapter, wrapping to `0` if past the end; inverse when `backwards == true`) so pressing Return / `⌘G` / `⇧⌘G` before tapping a row starts from the reader's current spot.

- **XHTML/HTML Visible Text Extractor (`EPUBTextExtractor`):**
  - Input: raw `Data` for a spine item (skipped if `mediaType` is `image/*` or non-HTML/XHTML/XML).
  - Strategy:
    1. Attempt strict `XMLParser` over the decoded UTF-8/UTF-16/Latin-1 bytes to accurately handle XHTML trees and standard XML entities.
    2. If `XMLParser` encounters a parse error (common in messy HTML5 EPUBs with unclosed `<br>`, `<img>`, `<meta>`, or named HTML entities like `&nbsp;`, `&mdash;`, `&hellip;`), fall back cleanly to a lightweight deterministic HTML tag/entity scanner so no chapter is silently dropped.
  - Exclusion rules (identical to JS DOM walker):
    - Only collect text inside `<body>` (or the whole document if no `<body>` tag exists).
    - Skip all descendant text inside `<head>`, `<script>`, `<style>`, `<noscript>`, `<svg>`, `<rt>`, `<rp>`.
    - Decode XML numeric entities (`&#...;`, `&#x...;`) and common HTML named entities (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`, `&nbsp;`, `&mdash;`, `&ndash;`, `&hellip;`, `&lsquo;`, `&rsquo;`, `&ldquo;`, `&rdquo;`).
    - Emit a single space separator at block element boundaries (`p`, `div`, `li`, `h1`–`h6`, `blockquote`, `br`, `tr`, `td`, `th`, `dt`, `dd`, `section`, `article`, `hr`) when adjacent text doesn't already have whitespace, preventing words across adjacent paragraphs from falsely fusing (`<p>end</p><p>start</p>` must not match `"endstart"`).
    - **Source whitespace normalization (identical in Swift and JS):** Outside `<pre>`/`<code>`, collapse every contiguous run of whitespace characters (`\s+`, including `\n`, `\r`, `\t`, spaces) to a single ASCII space `" "`, and drop whitespace-only text nodes that are direct children of `<ruby>` so pretty-printed EPUB XHTML (`<p>quick\n  brown</p>` and `<ruby>\n  漢<rt>かん</rt>\n  字<rt>じ</rt>\n</ruby>`) matches multi-word English phrases and Japanese ruby runs reliably. Normalize the user's query with the same whitespace collapsing (`\s+` → `" "`, trimmed at ends) before folding.

- **Session Cache (`EPUBSearchSession` actor):**
  - Owns a reference to `EPUBArchive` and caches `[Int: String]` (spineIndex → extracted normalized visible text) lazily on first search.
  - `search(query: String, displayLimit: Int = 500, maxTotalMatches: Int = 10_000) async throws -> EPUBSearchResults`:
    - Returns empty results immediately if `!EPUBSearchQueryRules.isSearchable(query)`.
    - Iterates `archive.spine` in order, calling `try Task.checkCancellation()` before each chapter, extracting & caching each chapter's visible text once, and scanning folded text for non-overlapping matches (advancing past each match's end).
    - Records lightweight `EPUBSearchLocator` entries for all matches across the book (up to `maxTotalMatches = 10_000`) while constructing rich `EPUBSearchMatch` snippets and `EPUBSearchChapterGroup` rows only for the first `displayLimit = 500` hits.

### 5.2 WebKit Highlight & Jump Bridge (`ReaderEngine/BookThemeCSSGenerator.swift`)

Extend `BookThemeCSSGenerator` CSS and `window.__taiyakuReader` JS bridge:

- **Highlight CSS:**
  - Add `.taiyaku-search-hit` styling matched to the active `BookTheme` (high-contrast warm amber/accent translucent highlight that reads cleanly on both light themes — Paper/Warm/Sepia/Sage/Slate — and dark themes — Dusk/Midnight/Black — without washing out text, plus subtle rounded corners `border-radius: 2px`).
  - Ensure `body *:not(...)` color override rules in `overridePublisherColors` do **not** strip `background-color` from `mark.taiyaku-search-hit` (add `:not(mark.taiyaku-search-hit)` to the `background-color: transparent !important` selector!).
- **JS Bridge Methods on `window.__taiyakuReader`:**
  - `clearSearchHighlight()`: unwraps every `mark.taiyaku-search-hit` by moving its children back into its parent and calling `parent.normalize()` so adjacent split `Text` nodes merge cleanly back into their original DOM state.
  - `highlightSearchMatch(query, occurrenceInChapter, fallbackUTF16Offset)`:
    1. Calls `clearSearchHighlight()` first.
    2. Walks `document.body` using `TreeWalker(document.body, NodeFilter.SHOW_TEXT)` skipping any text node with an ancestor matching `script, style, noscript, svg, rt, rp`, dropping whitespace-only text nodes whose direct parent is `ruby`, preserving whitespace inside `pre, code`, and otherwise collapsing `\s+` runs to a single `" "` while inserting block-boundary spaces identically to Swift.
    3. Builds the collapsed visible text alongside a per-UTF-16-unit map back to `(node, startOffset, endOffset)` in the raw DOM `Text` nodes, runs the same JS `normalize('NFKC')` + lowercase + `ß`/`ς`/`ı`/variation-selector fold (over whitespace-collapsed query), and finds all non-overlapping matches.
    4. Selects match at `occurrenceInChapter` (or, if out of range due to an unusual HTML quirk, picks the match whose plain-text offset is closest to `fallbackUTF16Offset`, or index 0 if any match exists).
    5. Wraps each affected `Text` node slice in `<mark class="taiyaku-search-hit">` (splitting `Text` nodes in reverse order so earlier node indices stay valid; never reparenting across element boundaries, so `<ruby>` and `<a>` remain intact).
    6. Computes the first `<mark>`'s `getBoundingClientRect()` and scrolls/pages to it:
       - In `.paged` mode: computes `absX = rect.left + window.scrollX`, snaps to `page = clamp(floor((absX + 4) / viewportWidth), 0, pageCount - 1)`, calls `window.scrollTo(page * viewportWidth, 0)`.
       - In `.scroll` mode: computes `absY = rect.top + window.scrollY`, scrolls to center/upper-third of viewport (`max(0, absY - window.innerHeight * 0.3)`).
    7. Returns `{ found: true/false, metrics: computeMetrics() }`.
  - **Reflow / `applyStyle` preservation:**
    - When `applyStyle` runs while a `mark.taiyaku-search-hit` is present in the DOM, prefer anchoring on the active `mark.taiyaku-search-hit` element (if currently on-screen) so tweaking font size or theme while inspecting a search match keeps that match on-screen!

### 5.3 Controller Coordination (`ReaderEngine/BookReaderViewController.swift`)

- Add pending search target state alongside `pendingTargetFragment` / `pendingTargetProgress`:
  - `private struct PendingSearchHighlight { let query: String; let occurrenceInChapter: Int; let fallbackUTF16Offset: Int }`
  - `private var pendingSearchHighlight: PendingSearchHighlight?`
  - `private var activeSearchHighlight: (chapterIndex: Int, target: PendingSearchHighlight)?`
- Add public methods on `BookReaderViewController`:
  - `navigateToSearchLocator(_ locator: EPUBSearchLocator, query: String, recordBackStack: Bool)`:
    - When `recordBackStack == true` (first jump from search, or jumping when not already stepping within the same search session): calls `pushCurrentLocationToBackStack()`.
    - If `locator.spineIndex == currentChapterIndex` and `isChapterReady`:
      - Immediately invokes `window.__taiyakuReader.highlightSearchMatch(...)`, updates `currentPageInChapter` / `currentChapterProgress`, emits snapshot + progress (using smooth page-flip gating in paged mode).
    - Otherwise (different chapter):
      - Sets `pendingSearchHighlight`, clears `pendingTargetFragment`/`pendingTargetProgress`, and calls `loadChapter(at: locator.spineIndex, transition: .fade)` (or `.none` for instant preference).
      - In `handleChapterReady`: checks `pendingSearchHighlight` first (before fragment/progress), invokes `highlightSearchMatch`, applies returned metrics, and reveals via `revealChapterAfterWebKitPaint` so the chapter opens directly on the highlighted match with zero flash!
  - `clearSearchHighlight()`:
    - Clears `pendingSearchHighlight` and `activeSearchHighlight`, and calls `window.__taiyakuReader.clearSearchHighlight()`.
  - Also clear `activeSearchHighlight` / `pendingSearchHighlight` automatically on `switchArchive(...)` (switching editions) and when navigating to a different chapter by turning pages / TOC / scrubbing.
  - Keep the highlight visible if the reader manually scrolls/turns pages within the same chapter? **Decision:** Clear the active search highlight automatically when the user manually navigates away to another chapter or taps **Done** on the match stepper; keep it lit on the page while stepping or reading that chapter so it doesn't vanish mid-sentence.

### 5.4 Search UI & Liquid Glass Integration (`ReaderEngine/BookReaderView.swift`)

- **Top HUD button & compact width geometry:**
  - Add a magnifying-glass `Button` (`Image(systemName: "magnifyingglass")`) to `topHUD` beside the TOC (`list.bullet`) and `Aa` buttons using `.taiyakuGlassSurface(in: Circle(), role: .regularChrome, interactive: true)` (tinted with `TaiyakuTheme.accent` while the search panel is open or a search highlight is active).
  - Accessibility label: `"Search Book"`.
  - On compact width (`horizontalSizeClass == .compact`), size top HUD circular buttons to `36pt` with `6pt` spacing (retaining `40pt` circles and `10pt` spacing on regular width) so the title capsule preserves usable width on 375–393pt iPhones even when `Back`, `Switch Edition`, `Search`, `TOC`, and `Aa` are all visible.
  - Wire `.keyboardShortcut("f", modifiers: .command)` for iPad hardware keyboards.
- **Search Presentation (`BookSearchView`):**
  - **iPad (`horizontalSizeClass == .regular`):** Docked `340pt` trailing side panel inside a root `HStack(spacing: 0)` beside `BookReaderRepresentable` (mutually exclusive with the Appearance side panel so they never stack). Opening or closing Search resizes `WKWebView` cleanly through `viewDidLayoutSubviews` → `applyLiveStyleUpdate` + anchor preservation so matches in the right-hand column are never covered. Tapping a result jumps live in the visible WebView beside the panel and highlights the active result row; closing the panel while a match is active hides the full HUD (`bridge.showHUD = false`) so the reader can read and step cleanly with the floating stepper pill.
  - **iPhone (`horizontalSizeClass == .compact`):** Presented via `.sheet` with `.presentationDetents([.medium, .large])` and `.presentationDragIndicator(.visible)`. Tapping a result dismisses the sheet, hides the full HUD (`bridge.showHUD = false`), jumps to the match, and immediately activates the floating match stepper pill.
  - **Search View Contents:**
    - Search text field (auto-focused on appear, `.submitLabel(.search)`, clear button) + Cancel/Close button. Pressing Return jumps to `initialMatchIndex(nearChapter:chapterProgress:backwards: false)` (or steps to the next match if a match is already active for the same query).
    - Status line:
      - Empty query: `"Search this book"` hint.
      - Below threshold (e.g. 1 Latin letter): `"Type at least 2 characters"` hint.
      - Scanning: inline `ProgressView` + `"Searching…"`.
      - Done: `"N matches"` (or `"500+ matches"` when `isTruncated` is true), or `"No matches found"`.
    - Results `List` grouped into `Section(group.chapterTitle)` rows showing `snippetPrefix` + **bold/accented `snippetMatch`** + `snippetSuffix` (2–3 line limit).
    - Retain the last query, results, and active match index in `BookReaderView` state for the open reader session so re-opening Search resumes where you left off (resetting cleanly if `activeEditionKey` changes).
- **Floating Match Stepper Pill (when `!bridge.showHUD && !showSearchPanel` and an active match exists):**
  - Compact horizontal Liquid Glass capsule centered above the bottom safe area (aligned to `TaiyakuChromeMetrics`), hidden whenever `bridge.showHUD` or `showSearchPanel` is open so bottom chrome never doubles up (while `bridge.showHUD == true`, the accented Search button in `topHUD` re-opens the Search panel with current results).
  - Contains:
    - `arrow.uturn.backward` button when `bridge.snapshot.canGoBack` is true (returns to the pre-search location and dismisses search highlight)
    - `magnifyingglass` button (re-opens Search panel with current query & results)
    - `chevron.up` (previous match across `allLocators`, wraps around)
    - `"\(activeIndex + 1) / \(totalCount)"` (monospaced digits; shows `500+` only in the list header, exact total or `10000+` when capped at `maxTotalMatches`)
    - `chevron.down` (next match across `allLocators`, wraps around)
    - `xmark` (clears active highlight and dismisses the stepper)
  - Also supports `⌘G` (next) and `⇧⌘G` (previous) on iPad keyboards whenever `results.allLocators` is non-empty, using `initialMatchIndex(nearChapter:chapterProgress:backwards:)` if no match is active yet.
  - **Back-stack discipline:** Record the reader's pre-search location once when entering search jumping (first hit tapped or first Return/`⌘G`), not on every subsequent Prev/Next step, so tapping **Back** returns to where you were *before* searching rather than cycling through every intermediate match.

---

## 5.5 Settled After Builder Check (Design Calls)

1. **Docked iPad Search panel:** Dock the `340pt` trailing Search panel beside `WKWebView` in an `HStack` rather than floating it over the right column of 2-column paged text; `BookReaderViewController` already reflows and re-anchors on viewport width change.
2. **Full-book stepping past 500 displayed rows:** Retain lightweight `EPUBSearchLocator` entries across all spine chapters (up to `10_000` hits) while building rich snippet rows/sections only for the first `500` hits, matching Taiyaku web's `"500+"` display cap with full-book Next/Prev navigation.
3. **Post-jump HUD auto-hide + Back button on stepper:** Auto-hide `bridge.showHUD` on tapping a hit on iPhone (and on closing the iPad Search panel with an active match) so the floating match stepper appears immediately, and include the `Back` button on the stepper whenever `canGoBack` is true.
4. **Source whitespace collapsing in both Swift and JS:** Collapse `\s+` → `" "` outside `<pre>`/`<code>` (and drop whitespace-only direct children of `<ruby>`) in both `EPUBTextExtractor` and JS `highlightSearchMatch` with a collapsed-to-original UTF-16 map so wrapped lines and pretty-printed `<ruby>` match reliably.
5. **Compact iPhone `topHUD` sizing:** Use `36pt` circle buttons with `6pt` spacing on compact width (`horizontalSizeClass == .compact`) so the title capsule stays legible even with all 6 controls visible.
6. **Position-aware initial stepping:** Return / `⌘G` / `⇧⌘G` without an active hit start from `initialMatchIndex(nearChapter:chapterProgress:backwards:)` rather than jumping back to Chapter 1.

---

## 6. Decisions Made vs. Left to the Builder

### Decided
- Approach 1: On-demand pure-Swift spine scan in `ArchiveReader` + in-memory per-session chapter text cache + single-chapter occurrence-matched transient `<mark>` highlight in `WKWebView`.
- Matching rules: NFKC + case-folded + web's special folds (`ß`, `ς`, `ı`/`i̇`, variation selectors), skipping `<rt>`/`<rp>`/`<head>`/`<script>`/`<style>`/`<noscript>`/`<svg>`, 2-code-point / 1-CJK-letter threshold, non-overlapping hits, 500-match display cap (`"500+"`).
- Single-edition scope (active `EPUBArchive` only); zero SQLite changes, zero Rust/web changes, zero new packages.
- Adaptive iOS 26 Liquid Glass UI: iPad undimmed trailing side panel, iPhone `.medium`/`.large` sheet, compact floating match stepper pill when reading with HUD hidden, single pre-search `backStack` push so **Back** returns to the reader's original spot.
- Vertical-writing axis support stays out of scope here and is handed off to `ios-epub-vertical`.

### Left to the Builder
- Exact debounce interval (target ~150–200 ms) and snippet character radius (~30 chars before/after).
- Exact highlight hex/alpha values per `BookTheme` (must maintain legible foreground contrast across all 8 themes, including `oledBlack` and `sepia`).
- Exact SwiftUI layout details of `BookSearchView` and the floating match stepper capsule (within `TaiyakuDesign` rules).
- Unit test fixtures in `ArchiveReaderTests` and `ReaderEngineTests` covering Latin, Japanese + `<ruby><rt>`, half-width kana, `ß`/`ς`, malformed HTML5 fallback, paragraph boundaries, 500+ truncation, cancellation, and generated CSS/JS bridge assertions.
