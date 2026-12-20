# iOS EPUB `/book`-First Engine, `Compare editions`, and `Interlinear` Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move Taiyaku server EPUBs on iOS onto the server's canonical `GET /api/works/{work}/book` block-and-sentence renderer across `One edition`, `Compare editions`, and `Interlinear` (with `Hide translation`), backed by a two-tier offline cache and shared web/iOS alignment contract, while keeping `EPUBArchive` intact for OPDS, local imports, and fallback.

**Architecture:** Add `/book` DTOs, HTTP ETag/status handling, and pure-Swift alignment/TOC/search/progress algorithms (`TaiyakuBookEngine`) to `TaiyakuAPI`, pinned by a new cross-client contract in `docs/contracts/book-alignment-layout.json`. Persist `/book` JSON and book images in a two-tier `BookCacheStore` in `Storage` (download-pinned vs evictable streamed cache, without adding `TaiyakuAPI` to `Storage`) wired to `DownloadManager` via a post-verification hook. Build a focused `/book` rendering pipeline in `ReaderEngine` (`TaiyakuBookPolicy`, `TaiyakuBookHTMLGenerator`, `TaiyakuBookURLSchemeHandler`, `TaiyakuBookReaderViewController`, `TaiyakuBookReaderView`) reusing `BookThemeCSSGenerator`, `BookWebView`, `ReaderLayoutStore` companion persistence, `ReaderPositionGate`, and `EndOfVolumeCoordinator`, and route Taiyaku EPUBs through it in `AppRouter` with transparent fallback to `EPUBArchive`.

**Tech Stack:** Swift 6 / SwiftPM (`TaiyakuKit`), UIKit + WebKit (`WKWebView`, `WKURLSchemeHandler`, `WKContentWorld`), SwiftUI (`TaiyakuDesign` Liquid Glass), GRDB (`Storage`), Swift Testing (`swift test`), Vitest (`web/tests/contracts.test.ts`), XcodeGen / `xcodebuild` (Simulator verification).

**Spec:** [docs/superpowers/specs/2026-12-18-ios-side-by-side-editions-design.md](../specs/2026-12-18-ios-side-by-side-editions-design.md) (Track 2: Sections 1–4, 6–8)

## Global Constraints

- Pure-Swift core logic in `TaiyakuKit` must remain unit-testable on macOS via `swift test --package-path clients/ios/Packages/TaiyakuKit` without an iOS Simulator. Gate UIKit/WebKit code behind `#if canImport(UIKit)`.
- Keep module dependency boundaries intact: `Storage` depends only on `CoreModels` and `GRDB` (never `TaiyakuAPI`); `DownloadEngine` does not depend on `TaiyakuAPI`; `ReaderEngine` does not depend on `Storage`.
- Conform to `docs/contracts/book-appearance.json` (8 themes, 13 iOS fonts, 3 transitions), `docs/contracts/book-japanese.json` (language tags, kana+kanji heuristic, vertical resolution), `docs/contracts/position-saves.json`, and `docs/contracts/progress-protocol.json` (`epub-v1:<sha256>:<blocks>`).
- Wide-screen side-by-side threshold is `BookThemeCSSGenerator.twoColumnMinWidth` (`760.0` pt). In `Compare editions`, `>= 760.0` pt renders 2 equal columns row-by-row and `< 760.0` pt stacks each aligned row vertically.
- Security boundary: scripts inside rendered EPUBs never run (`allowsContentJavaScript = false`, strict CSP `script-src 'none'`, `BookContentPolicy.networkBlockRules`), all reader JS runs in an isolated `WKContentWorld`, and book images are served locally via `WKURLSchemeHandler`.
- Offline per-edition gating (Spec 6.1 decision 2b): when offline, only editions with `downloadState.isCompleted` are selectable for active/companion reading. If offline with 1 downloaded EPUB edition and saved preference is `.compare` or `.interlinear`, fall back to `.oneEdition` without overwriting the saved preference.
- Only the active edition owns progress writes (`PUT /api/works/{work}/progress` with exact 0-based `slot = blockIndex` and `end: { kind: "epub", revision }` when `progress_revision` is present and end content is visible), `ReaderPositionGate`, `ServerPositionOffer`, and `EndOfVolumeCoordinator`.
- `EPUBArchive` stays untouched for OPDS catalogs, local imports, `403`/`404` or `/book` fetch fallbacks, and offline downloaded Taiyaku EPUBs without a pinned `/book` entry.
- Never use the word "folder" in UI text, docs, or new code; use "directory".
- Follow `AGENTS.md` hand-mutation discipline before trusting new tests, and update `clients/ios/README.md` and `docs/contracts/README.md` in the same PR.

## Review Focus

1. **UTF-16 surrogate pairs and zero-width trailing inline images in `Mark` ranges:** Emoji or non-BMP characters (2 UTF-16 code units) with overlapping `italic`/`ruby`/`link` marks plus a zero-width `image` mark at `start == end == text.utf16.count` must slice on UTF-16 boundaries without crashing or splitting a Unicode scalar (pinned in Task 4).
2. **Offline per-edition gating despite full `/book` JSON on disk:** When offline on a 3-edition work with only 1 downloaded edition, undownloaded editions in the pinned `/book` JSON must not appear selectable, effective mode must fall back to `.oneEdition` while preserving saved `.compare`/`.interlinear` preference, and downloading a 2nd edition or going online restores it (pinned in Task 4 & Task 7).
3. **Download-only (`403`) and pre-`/book` (`404`) servers during download pinning and open:** Finishing an EPUB download against a `403` or `404` server must skip `/book` pinning cleanly, mark the `.epub` download `.completed`, and open via `EPUBArchive` with an explanation in the edition menu (pinned in Task 1, Task 3, & Task 7).
4. **Two-tier cache isolation on Clear Cache vs source edit/removal:** Settings → Clear Cache must remove streamed `/book` JSON and images while leaving pinned downloaded books intact; editing a source's URL/kind/credentials or deleting a source must purge **both** streamed and pinned tiers (pinned in Task 3 & Task 7).
5. **Double-tap sentence highlight near outer edge in Paged `Compare editions`:** Double-tapping a sentence inside a Compare column near the left/right third within 300ms must highlight the aligned sentence pair across columns without turning the page; tapping elsewhere, swapping editions, or leaving Compare clears the highlight (pinned in Task 5 & Task 6).

---

## File Map

- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/BookReaderPreferences.swift` — add `BookEditionViewMode`, `editionViewMode`, `hideInterlinearTranslation`, and optional `blockIndex` / `charOffsetInBlock` on `BookLocator`.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuBookDTOs.swift` — Codable `/api/works/{work}/book` schema (`TaiyakuBookDocument`, `TaiyakuBookEdition`, `TaiyakuBookBlock`, `TaiyakuBookMark`, `TaiyakuBookLinkTarget`, `TaiyakuBookFigure`, `TaiyakuBookAlignment`, `TaiyakuBookFetchResult`, `TaiyakuBookUnavailableReason`).
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift` — add `fetchBook(work:etag:)`, `bookImageURL(work:edition:index:imageVersion:)`, `fetchBookImageData(work:edition:index:imageVersion:etag:)`; preserve `blockIndex` in `readingProgress(from:detail:volumeID:)`.
- Create: `docs/contracts/book-alignment-layout.json` — shared JSON contract for `blockSpan`, `counterpart`, `alignedRows`, `sentenceMap`, `sentenceSpan`, and `interlinearGroups`.
- Modify: `docs/contracts/README.md` — add row for `book-alignment-layout.json`.
- Modify: `web/tests/contracts.test.ts` — verify `book-alignment-layout.json` against `web/src/book.ts` and interlinear grouping rule.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuBookEngine.swift` — pure-Swift `blockSpan`, `counterpart`, `alignedRows`, `sentenceMap`, `sentenceSpan`, `interlinearTranslationRange`, `contents`, `entryAt`, `search`, `characterStarts`, `bookProgress`, `blockAt`, `isJapanese`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift` — add migration `v15_taiyaku_book_cache`.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/Storage/BookCacheStore.swift` — two-tier (`pinned` + `streamed`) metadata store and disk layout helper for `/book` JSON and book images.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift` — clear `taiyaku_book_cache` rows in `deleteSource(id:)`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/ProgressStore.swift` — clear `taiyaku_book_cache` rows in `clearCheckedSaveState(forSourceID:resetPendingKnewToEmpty:)`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/DownloadEngine/DownloadManager.swift` — add `DownloadPostVerificationOutcome` and optional `postVerificationHook` invoked after ZIP verification and archive placement before settling `.completed`.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookPolicy.swift` — pure-Swift mode availability, offline per-edition gating, responsive layout rules, companion resolution/swap, vertical Japanese & furigana rules, reset policy, and unavailable copy.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookHTMLGenerator.swift` — pure-Swift HTML5/CSS/JS generator for `One edition`, `Compare editions`, and `Interlinear` with UTF-16 `Mark` rendering, figures, verse line numbers, themes/fonts, and isolated `WKContentWorld` bridge script.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookURLSchemeHandler.swift` — `WKURLSchemeHandler` for `taiyaku-book://` serving generated HTML and cached/fetched book images with offline placeholder SVG.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift` — add optional `blockIndex: Int? = nil` to `ReconciledReaderTarget`.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookReaderViewController.swift` — UIKit `/book` WebView controller supporting Scroll & Paged modes, canonical `(blockIndex, charOffsetInBlock)` anchoring, `TAP_MS`/`DOUBLE_TAP_MS` sentence-pair highlighting, footnote/link/figure routing, Back stack, search highlighting, and active-only exact-`blockIndex` progress emission.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookSearchController.swift` — cross-platform `@Observable` search controller wrapping `TaiyakuBookEngine.search`.
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookReaderView.swift` — SwiftUI reader chrome, HUD edition menu, Compare column header bar, `Aa` sheet, TOC, Search panel/stepper, Footnote popup sheet, Full-screen Figure viewer sheet, `ServerPositionOffer`, `EndOfVolumeCoordinator`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift` — accept optional `bookModeUnavailableMessage: String?` to display in `BookEditionSwitcherSheet` when falling back to `EPUBArchive` on a Taiyaku EPUB.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` — wire `BookCacheStore`, `DownloadManager.postVerificationHook`, instant-cached `/book` open + background ETag revalidation, offline per-edition gating, `EPUBArchive` fallback, exact `blockIndex` progress sync & conflict offers, companion persistence, Clear Cache & source cleanup.
- Modify: `clients/ios/README.md` — document EPUB `/book`-first engine, `Compare editions`, and `Interlinear`.

---

### Task 1: Core Preferences, `BookLocator.blockIndex`, and `/book` API Client & Models

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/BookReaderPreferences.swift:296-440`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuBookDTOs.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift:180-190,430-471,580-610`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuBookAPITests.swift`

**Interfaces:**
- Consumes: `BookReaderPreferences`, `BookLocator`, `TaiyakuClient.performRawRequest(_:rejectForeignRedirect:)`, `TaiyakuClient.buildEndpointURL(encodedPath:queryItems:)`, `TaiyakuClient.percentEncodePathSegment(_:)`, `SourceAuthorization.covers(_:)`
- Produces:
  - `public enum BookEditionViewMode: String, Sendable, Hashable, Codable, CaseIterable { case oneEdition, compare, interlinear }` with `displayName: String` (`"One edition"`, `"Compare editions"`, `"Interlinear"`)
  - `BookReaderPreferences.editionViewMode: BookEditionViewMode` (default `.oneEdition`) and `BookReaderPreferences.hideInterlinearTranslation: Bool` (default `false`)
  - `BookLocator(chapterIndex: Int, chapterProgress: Double, bookProgress: Double, blockIndex: Int? = nil, charOffsetInBlock: Int? = nil)`
  - `TaiyakuBookDocument`: `title: String`, `hub: String?`, `editions: [String: TaiyakuBookEdition]`, `alignments: [TaiyakuBookAlignment]`
  - `TaiyakuBookEdition`: `label: String`, `language: String?`, `pageProgressionDirection: String?`, `blocks: [TaiyakuBookBlock]`, `documentStarts: [Int]`, `figures: [TaiyakuBookFigure]` (default `[]`), `imageVersion: String?`, `progressRevision: String?`, `hasCharacters: Bool` (from optional `"characters": true`)
  - `TaiyakuBookBlock`: `text: String`, `heading: Bool`, `line: Int?`, `sentences: [[Int]]`, `marks: [TaiyakuBookMark]` (default `[]`)
  - `TaiyakuBookLinkTarget`: `note: Bool`, `block: Int?`, `url: String?`
  - `TaiyakuBookMark`: `enum` (`italic(start:end:)`, `bold(start:end:)`, `sup(start:end:)`, `sub(start:end:)`, `ruby(start:end:reading:)`, `link(start:end:target:)`, `image(start:end:image:alt:link:)`) with `start: Int` and `end: Int`
  - `TaiyakuBookFigure`: `before: Int`, `image: Int`, `alt: String`, `document: Int?`, `link: TaiyakuBookLinkTarget?`, `isFullPage: Bool` (from optional `"page": true`), `width: Int?`, `height: Int?`
  - `TaiyakuBookAlignment`: `to: String`, `links: [[Int]]`, `sentences: [[Int]]`, `pins: [[Int]]` (default `[]`)
  - `public enum TaiyakuBookUnavailableReason: String, Sendable, Equatable, Codable { case streamingNotAllowed, endpointUnsupported }`
  - `public enum TaiyakuBookFetchResult: Sendable, Equatable { case document(TaiyakuBookDocument, rawJSON: Data, etag: String?); case notModified(etag: String?); case unavailable(TaiyakuBookUnavailableReason) }`
  - `public enum TaiyakuBookImageFetchResult: Sendable, Equatable { case image(data: Data, mimeType: String?, etag: String?); case notModified(etag: String?) }`
  - `TaiyakuClient.fetchBook(work: String, etag: String?) async throws -> TaiyakuBookFetchResult`
  - `TaiyakuClient.bookImageURL(work: String, edition: String, index: Int, imageVersion: String?) throws -> URL`
  - `TaiyakuClient.fetchBookImageData(work: String, edition: String, index: Int, imageVersion: String?, etag: String?) async throws -> TaiyakuBookImageFetchResult`

- [ ] **Step 1: Write failing tests for preferences, `BookLocator`, `/book` DTO decoding, and HTTP client behavior**

In `Tests/CoreModelsTests/CoreModelsTests.swift`:
- `testBookEditionViewModeDefaultsAndLegacyDecode`: decoding pre-Plan-2 `BookReaderPreferences` JSON (without `editionViewMode` or `hideInterlinearTranslation`) defaults to `.oneEdition` and `false`; round-tripping `.compare` and `hideInterlinearTranslation = true` preserves both.
- `testBookLocatorBlockIndexBackwardCompatibility`: decoding legacy `BookLocator` JSON without `blockIndex`/`charOffsetInBlock` sets both to `nil`; encoding/decoding `BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.4, blockIndex: 42, charOffsetInBlock: 17)` preserves exact values.

In `Tests/TaiyakuAPITests/TaiyakuBookAPITests.swift` (using a `URLProtocol` stub, no loopback sockets):
- `testDecodeBookDocumentMatchesServerWireSchema`: decodes a full `/api/works/{work}/book` fixture with `hub: "ja"`, `alignments` array (`to`, `links`, `sentences`, `pins`), omitted `figures`/`marks`/`image_version`/`progress_revision` defaults, all 7 `Mark` kinds (`italic`, `bold`, `sup`, `sub`, `ruby`, `link` with `block`/`url`/`note`, zero-width `image` with optional `link`), `Figure` with `page: true`, `width`, `height`, `document`, and nullable `hub: null` empty-book response.
- `testFetchBookSendsIfNoneMatchAndHandles304`: passes `etag: "\"abc\""` -> asserts `If-None-Match` header is `"\"abc\""` and HTTP `304` returns `.notModified(etag:)`.
- `testFetchBookReturnsUnavailableOn403And404`: HTTP `403` returns `.unavailable(.streamingNotAllowed)`; HTTP `404` returns `.unavailable(.endpointUnsupported)` (Review Focus #3).
- `testFetchBookRejects401AndForeignRedirect`: HTTP `401` throws `TaiyakuAPIError.unauthorized`; redirect to a foreign host does not return `.unavailable` or leak credentials.
- `testBookImageURLAndFetchWithVersionAndETag`: verifies percent-encoding of `work`/`edition`, `?v={image_version}` query item (omitted when `nil`), `If-None-Match` -> `.notModified`, and `200` -> `.image(data:mimeType:etag:)`.
- `testReadingProgressFromServerBookPositionPreservesExactBlockIndex`: `TaiyakuClient.readingProgress(from:detail:volumeID:)` for a book edition with `slot: 42` sets `progress.bookLocator?.blockIndex == 42`.

- [ ] **Step 2: Run targeted tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "CoreModelsTests|TaiyakuBookAPITests"`
Expected: FAIL (missing `BookEditionViewMode`, `TaiyakuBookDocument`, `fetchBook`, etc.).

- [ ] **Step 3: Implement CoreModels extensions, `TaiyakuBookDTOs.swift`, and `TaiyakuClient` `/book` methods**

1. In `Sources/CoreModels/BookReaderPreferences.swift`: add `BookEditionViewMode`, add `editionViewMode` and `hideInterlinearTranslation` to `BookReaderPreferences` (preserving `decodeIfPresent` compatibility), and add optional `blockIndex` and `charOffsetInBlock` (clamped `>= 0` when present) to `BookLocator`.
2. Create `Sources/TaiyakuAPI/TaiyakuBookDTOs.swift` decoding the exact server JSON keys (`page_progression_direction`, `document_starts`, `image_version`, `progress_revision`, `characters`, `page`) and custom `Decodable`/`Encodable` for `TaiyakuBookMark` keyed on `"kind"`.
3. In `Sources/TaiyakuAPI/TaiyakuClient.swift`:
   - Implement `fetchBook(work:etag:)` using `performRawRequest(request, rejectForeignRedirect: true)` and `authorization?.covers(finalURL) ?? true`: map `200` -> decode `TaiyakuBookDocument` + return `.document(..., rawJSON: data, etag:)`, `304` -> `.notModified(etag:)`, `403` -> `.unavailable(.streamingNotAllowed)`, `404` -> `.unavailable(.endpointUnsupported)`, `401` -> throw `.unauthorized`, other -> throw `.httpStatus`.
   - Implement `bookImageURL(work:edition:index:imageVersion:)` and `fetchBookImageData(work:edition:index:imageVersion:etag:)` (using `pageTimeout`).
   - Update `readingProgress(from:detail:volumeID:)` so book editions populate `BookLocator(..., blockIndex: clampedSlot)`.

- [ ] **Step 4: Run targeted tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "CoreModelsTests|TaiyakuAPITests"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/CoreModels/BookReaderPreferences.swift \
  clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuBookDTOs.swift \
  clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift \
  clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/CoreModelsTests.swift \
  clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuBookAPITests.swift
git commit -m "Add iOS /book models, preferences, and API client"
```

---

### Task 2: Shared Alignment Contract (`book-alignment-layout.json`) and Pure-Swift `TaiyakuBookEngine`

**Files:**
- Create: `docs/contracts/book-alignment-layout.json`
- Modify: `docs/contracts/README.md`
- Modify: `web/tests/contracts.test.ts`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuBookEngine.swift`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/BookAlignmentContractTests.swift`

**Interfaces:**
- Consumes: `TaiyakuBookDocument`, `TaiyakuBookEdition`, `TaiyakuBookBlock`, `EPUBJapaneseDetector` (from `ArchiveReader`, already a dependency of `TaiyakuAPI`)
- Produces:
  - `public struct AlignedBookRow: Sendable, Equatable { public let primary: Range<Int>; public let companion: Range<Int> }`
  - `public struct TaiyakuBookTOCEntry: Sendable, Equatable, Identifiable { public let blockIndex: Int; public let lines: [String]; public var title: String; public var id: Int }`
  - `public struct TaiyakuBookSearchHit: Sendable, Equatable, Identifiable { public let id: String; public let editionKey: String; public let blockIndex: Int; public let utf16Start: Int; public let utf16End: Int; public let excerpt: String; public let matchRangeInExcerpt: Range<Int> }`
  - `public enum TaiyakuBookEngine`:
    - `static func editionOrder(in book: TaiyakuBookDocument) -> [String]` (`[hub, ...othersSortedLexicographically]`)
    - `static func nextEdition(in book: TaiyakuBookDocument, after current: String) -> String?`
    - `static func blockSpan(in book: TaiyakuBookDocument, from: String, to: String, blockIndex: Int) -> Range<Int>` (exact port of `web/src/book.ts` `span`)
    - `static func counterpart(in book: TaiyakuBookDocument, from: String, to: String, blockIndex: Int) -> Int` (exact port of `web/src/book.ts` `counterpart`)
    - `static func alignedRows(in book: TaiyakuBookDocument, primary: String, companion: String) -> [AlignedBookRow]` (exact port of `web/src/book.ts` `rows` / `columns`)
    - `static func sentenceStarts(in blocks: [TaiyakuBookBlock]) -> [Int]`
    - `static func sentenceMap(in book: TaiyakuBookDocument, from: String, to: String) -> [Range<Int>]` (single-pass O(N) port of `web/src/book.ts` `sentenceMap`)
    - `static func sentenceSpan(in book: TaiyakuBookDocument, from: String, to: String, sentenceIndex: Int) -> Range<Int>`
    - `static func interlinearTranslationRange(map: [Range<Int>], sentenceIndex: Int) -> Range<Int>?` (exact port of `web/src/BookReader.tsx` `setUnder`: returns `nil` when empty or when `sentenceIndex + 1` maps to the exact same range)
    - `static func contents(of blocks: [TaiyakuBookBlock]) -> [TaiyakuBookTOCEntry]` (groups contiguous `heading == true` blocks)
    - `static func entryIndex(in entries: [TaiyakuBookTOCEntry], at blockIndex: Int) -> Int?`
    - `static func isSearchQueryReady(_ query: String) -> Bool` (CJK >= 1 non-space char, else >= 2 non-space chars after folding)
    - `static func search(editionKey: String, blocks: [TaiyakuBookBlock], query: String, maxHits: Int = 500) -> [TaiyakuBookSearchHit]` (case- and NFKC-folded search matching `web/src/bookSearch.ts`, returning original UTF-16 offsets)
    - `static func characterStarts(of blocks: [TaiyakuBookBlock]) -> [Int]` (UTF-16 prefix sums)
    - `static func bookProgress(starts: [Int], blockIndex: Int) -> Double`
    - `static func blockIndex(starts: [Int], progress: Double) -> Int`
    - `static func isJapanese(edition: TaiyakuBookEdition) -> Bool` (language tag via `EPUBJapaneseDetector.metadataHint(forLanguage:)`, else kana+kanji heuristic over first 50 blocks)

- [ ] **Step 1: Create `docs/contracts/book-alignment-layout.json` and failing contract tests on both web and iOS**

Create `docs/contracts/book-alignment-layout.json` with a realistic 3-edition book fixture (`hub: "ja"`, non-hub `"en"` and `"fr"`) containing:
- 1:1 links, 1:N split, N:1 merge, empty/gap on hub side (`[3, 3, 2, 3]`) and on non-hub side (`[4, 5, 4, 4]`), and trailing blocks.
- Sentence links covering 1:1, 2:1 shared translation, 1:2 split, and unmapped `[0, 0]` gap.
- Expected vector tables for: `blockSpans` (same-edition, direct, inverted, hub-composed `"en" -> "fr"`, gap), `counterparts` (including gap landing), `alignedRows` (`ja`/`en`, `en`/`ja`, and non-hub `en`/`fr`), `sentenceMaps` (`ja -> en`, `en -> ja`, `en -> fr`), `sentenceSpans`, and `interlinearGroups` (showing shared translation once after the last consecutive source sentence that maps to it).

Update `docs/contracts/README.md` with a row for `book-alignment-layout.json`.

In `web/tests/contracts.test.ts`: add a `describe('book-alignment-layout contract', ...)` block loading `book-alignment-layout.json` and asserting `span`, `counterpart`, `rows`, `sentenceMap`, `sentenceSpan`, and `setUnder`-equivalent grouping against every vector.

In `Tests/TaiyakuAPITests/BookAlignmentContractTests.swift`:
- `testBookAlignmentLayoutContractVectors`: loads `docs/contracts/book-alignment-layout.json` via parent-directory walk and asserts every `blockSpans`, `counterparts`, `alignedRows`, `sentenceMaps`, `sentenceSpans`, and `interlinearGroups` vector against `TaiyakuBookEngine`.
- `testTOCGroupingAndEntryAt`: contiguous headings merge into one entry with multi-line `lines`; non-contiguous headings stay separate; `entryIndex` returns `nil` before first heading and last `<= blockIndex` thereafter.
- `testSearchFoldingUTF16AndCJKMinimumLength`: 1-char CJK query is ready, 1-char Latin query is not, 2-char Latin query matches case-insensitively and across NFKC width/accent forms (`ＡＢＣ`, `ß`/`ss`, `ｶﾞ`/`が`) with exact UTF-16 offsets into original `block.text`.
- `testCharacterStartsProgressAndBlockAtRoundTrip`: verifies `characterStarts`, `bookProgress` in `[0, 1]`, and `blockIndex(starts:progress:)` binary search including empty-blocks edge case.
- `testIsJapaneseLanguageTagAndFallbackHeuristic`: delegates to `EPUBJapaneseDetector` rules (matching `book-japanese.json`), inspecting up to 50 blocks when `language` is `nil` or `"und"`.

- [ ] **Step 2: Verify web contract passes (confirming fixture matches web) and iOS tests fail**

Run:
- `pnpm --dir web exec vitest run --project node tests/contracts.test.ts` (Expected: PASS — proves contract vectors match web's exact implementation.)
- `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookAlignmentContractTests` (Expected: FAIL — `TaiyakuBookEngine` missing.)

- [ ] **Step 3: Implement `TaiyakuBookEngine.swift`**

Create `Sources/TaiyakuAPI/TaiyakuBookEngine.swift` implementing every signature above with exact algorithmic parity to `web/src/book.ts` (`span`, `counterpart`, `columns`, `rows`, `sentenceMap`, `sentenceSpan`, `contents`, `entryAt`, `starts`, `through`, `blockAt`), `web/src/BookReader.tsx` (`setUnder`), and `web/src/bookSearch.ts` (NFKC/case/voicing-mark folding with UTF-16 offset map).

- [ ] **Step 4: Run web and iOS tests to verify both pass**

Run:
- `pnpm --dir web exec vitest run --project node tests/contracts.test.ts`
- `swift test --package-path clients/ios/Packages/TaiyakuKit --filter BookAlignmentContractTests`
Expected: PASS on both.

- [ ] **Step 5: Commit**

```bash
git add docs/contracts/book-alignment-layout.json \
  docs/contracts/README.md \
  web/tests/contracts.test.ts \
  clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuBookEngine.swift \
  clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/BookAlignmentContractTests.swift
git commit -m "Add book-alignment-layout contract and Swift TaiyakuBookEngine"
```

---

### Task 3: Two-Tier `/book` Offline Cache Store (`v15`) and `DownloadManager` Pinning Hook

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift:513-542`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/Storage/BookCacheStore.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift:89-128`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/ProgressStore.swift:1207-1225`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/DownloadEngine/DownloadManager.swift:1418-1520,2520-2590`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/BookCacheStoreTests.swift`
- Modify Test: `clients/ios/Packages/TaiyakuKit/Tests/DownloadEngineTests/DownloadManagerTests.swift`

**Interfaces:**
- Consumes: `DatabaseManager`, `AppFileDirectories.sanitizePathComponent(_:)`, `DownloadRecord`, `MediaKind`
- Produces:
  - Migration `v15_taiyaku_book_cache` creating table `taiyaku_book_cache (volumeID TEXT PRIMARY KEY, sourceID TEXT NOT NULL, workSlug TEXT NOT NULL, etag TEXT, isPinned INTEGER NOT NULL DEFAULT 0, pinnedEditionsJSON TEXT NOT NULL DEFAULT '[]', streamedBytes INTEGER NOT NULL DEFAULT 0, updatedAt REAL NOT NULL, lastAccessedAt REAL NOT NULL)` with `idx_taiyaku_book_cache_sourceID`.
  - `public struct CachedBookRecord: Sendable, Equatable`: `volumeID`, `sourceID`, `workSlug`, `etag: String?`, `isPinned: Bool`, `pinnedEditions: Set<String>`, `streamedBytes: Int64`, `updatedAt: Date`, `lastAccessedAt: Date`.
  - `public final class BookCacheStore: Sendable`:
    - `init(database: DatabaseManager, pinnedRootDirectory: URL, streamedRootDirectory: URL)`
    - `saveBookJSON(_ data: Data, etag: String?, volumeID: String, sourceID: String, workSlug: String, pinEditionKey: String?) throws`
    - `loadBookJSON(volumeID: String) throws -> (data: Data, record: CachedBookRecord)?` (prefers pinned directory if present, else streamed; updates `lastAccessedAt`)
    - `saveImage(_ data: Data, mimeType: String?, volumeID: String, sourceID: String, editionKey: String, imageIndex: Int, imageVersion: String?, pinned: Bool) throws`
    - `loadImage(volumeID: String, editionKey: String, imageIndex: Int, expectedImageVersion: String?) -> (data: Data, mimeType: String?)?` (checks pinned tier then streamed tier; ignores entries whose stored `imageVersion` disagrees with non-nil `expectedImageVersion`)
    - `unpinEdition(_ editionKey: String, volumeID: String, sourceID: String) throws` (deletes that edition's pinned images; if no pinned editions remain for the volume, removes the volume's pinned directory and clears `isPinned`)
    - `clearStreamedCache() throws` (deletes streamed files & non-pinned rows; NEVER deletes pinned files or pinned rows)
    - `enforceStreamedLimit(_ limitBytes: Int64) throws` (LRU-evicts oldest `lastAccessedAt` non-pinned streamed volumes only)
    - `removeAll(forSourceID sourceID: String) throws` (deletes BOTH pinned and streamed directories + DB rows for `sourceID`)
  - `public enum DownloadPostVerificationOutcome: Sendable, Equatable { case completed; case failed(String) }`
  - `DownloadManager.setPostVerificationHook(_ hook: (@Sendable (_ record: DownloadRecord, _ mediaKind: MediaKind) async -> DownloadPostVerificationOutcome)?)` (runs after ZIP verification & moving the archive to `destinationURL`, before `settle(.completed(...))`; when `.failed(reason)` is returned, settles `.failed(reason:)` and cleans up or retains per failure policy).

- [ ] **Step 1: Write failing tests for `BookCacheStore`, cascade cleanup, and `DownloadManager` hook**

In `Tests/StorageTests/BookCacheStoreTests.swift`:
- `testStreamedSaveLoadAndLRUEviction`: saves two streamed books + images, enforces tight `limitBytes` -> evicts older `lastAccessedAt` entry while keeping newer.
- `testClearStreamedCachePreservesPinnedBooks`: saves one pinned book (with edition `"en"` images) and one streamed book; calls `clearStreamedCache()` -> streamed JSON/images are removed, pinned JSON/images and `isPinned == true` remain intact (Review Focus #4).
- `testUnpinEditionRetainsSharedBookUntilLastPinnedEditionRemoved`: pins `"en"` and `"ja"` for the same volume; `unpinEdition("en", ...)` deletes `"en"` pinned images while keeping `book.json` and `"ja"` images; `unpinEdition("ja", ...)` removes the volume's pinned directory and sets `isPinned == false`.
- `testImageVersionMismatchInvalidatesCachedImage`: saves image with `imageVersion: "v1"`, loads with `expectedImageVersion: "v2"` -> returns `nil`.
- `testRemoveAllForSourcePurgesBothTiersAndCatalogAndProgressClearRows`: `removeAll(forSourceID:)` removes both pinned and streamed files + DB rows; `CatalogStore.deleteSource(id:)` and `ProgressStore.clearCheckedSaveState(forSourceID:resetPendingKnewToEmpty: true)` delete `taiyaku_book_cache` rows (Review Focus #4).

In `Tests/DownloadEngineTests/DownloadManagerTests.swift`:
- `testPostVerificationHookRunsBeforeCompletedAndAllowsCleanSkip`: completes a valid EPUB download with a hook that records `(record.editionKey, mediaKind == .epub)` and returns `.completed` -> download settles `.completed` only after hook returns (covers `403`/`404` clean skip in Review Focus #3).
- `testPostVerificationHookFailurePreventsCompletedState`: hook returns `.failed("Offline book data failed to cache")` -> download settles `.failed(reason:)` rather than `.completed`.

- [ ] **Step 2: Run targeted tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "BookCacheStoreTests|DownloadManagerTests"`
Expected: FAIL (missing `BookCacheStore`, `v15`, `setPostVerificationHook`).

- [ ] **Step 3: Implement migration `v15`, `BookCacheStore`, cleanup hooks, and `DownloadManager.postVerificationHook`**

1. Add `v15_taiyaku_book_cache` to `Sources/Storage/DatabaseManager.swift`.
2. Create `Sources/Storage/BookCacheStore.swift` using `AppFileDirectories.sanitizePathComponent` (or SHA-256 hex subdirectories matching `AppRouter`'s `EPUBCache` layout) under `pinnedRootDirectory/<sourceHash>/<volumeHash>/` and `streamedRootDirectory/<sourceHash>/<volumeHash>/`, storing image metadata (`mimeType`, `imageVersion`) in a small sidecar JSON or envelope alongside each cached image file.
3. Add `DELETE FROM taiyaku_book_cache WHERE sourceID = ?` to `CatalogStore.deleteSource(id:)` and `ProgressStore.clearCheckedSaveState(forSourceID:resetPendingKnewToEmpty:)`.
4. Add `DownloadPostVerificationOutcome` and `setPostVerificationHook` to `Sources/DownloadEngine/DownloadManager.swift`, invoking it right after archive verification/move + cover thumbnail generation and before `settle(.completed(...))`. If `.failed(let reason)` is returned, remove the staged/placed file and settle `.failed(reason: reason)`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "BookCacheStoreTests|DownloadManagerTests"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift \
  clients/ios/Packages/TaiyakuKit/Sources/Storage/BookCacheStore.swift \
  clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift \
  clients/ios/Packages/TaiyakuKit/Sources/Storage/ProgressStore.swift \
  clients/ios/Packages/TaiyakuKit/Sources/DownloadEngine/DownloadManager.swift \
  clients/ios/Packages/TaiyakuKit/Tests/StorageTests/BookCacheStoreTests.swift \
  clients/ios/Packages/TaiyakuKit/Tests/DownloadEngineTests/DownloadManagerTests.swift
git commit -m "Add two-tier BookCacheStore and DownloadManager pinning hook"
```

---

### Task 4: Pure-Swift `TaiyakuBookPolicy` and `TaiyakuBookHTMLGenerator`

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookPolicy.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookHTMLGenerator.swift`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/TaiyakuBookPolicyTests.swift`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/TaiyakuBookHTMLGeneratorTests.swift`

**Interfaces:**
- Consumes: `BookReaderPreferences`, `BookEditionViewMode`, `BookTheme`, `BookFontFamily`, `BookThemeCSSGenerator.twoColumnMinWidth`, `TaiyakuBookDocument`, `TaiyakuBookEngine`, `TaiyakuBookUnavailableReason`, `Edition`
- Produces:
  - `public enum TaiyakuBookPolicy`:
    - `static let wideViewportMinWidth: Double` (`760.0`)
    - `static func eligibleEditions(from editions: [Edition], in book: TaiyakuBookDocument?) -> [Edition]` (filters `mediaKind == .epub` and, when `book != nil`, present in `book.editions`)
    - `static func selectableEditions(from editions: [Edition], in book: TaiyakuBookDocument?, isOffline: Bool) -> [Edition]` (when `isOffline`, filters to `downloadState.isCompleted`)
    - `static func effectiveViewMode(preferred: BookEditionViewMode, selectableEditions: [Edition], hasBookDocument: Bool) -> BookEditionViewMode`
    - `static func usesSideBySideColumns(mode: BookEditionViewMode, viewportWidth: Double) -> Bool`
    - `static func resolvedCompanionEdition(activeEditionKey: String, preferredCompanionKey: String?, selectableEditions: [Edition]) -> Edition?`
    - `static func resolvesToVertical(mode: BookEditionViewMode, writingDirection: BookWritingDirection, activeEdition: TaiyakuBookEdition) -> Bool`
    - `static func showsFuriganaToggle(mode: BookEditionViewMode, activeEdition: TaiyakuBookEdition, companionEdition: TaiyakuBookEdition?) -> Bool`
    - `static func allowsTwoColumnOnWideScreens(mode: BookEditionViewMode, layoutMode: BookLayoutMode) -> Bool`
    - `static func twoColumnDisabledReason(mode: BookEditionViewMode) -> String?` (`"Not available while comparing editions"` for `.compare`, `"Not available in interlinear mode"` for `.interlinear`)
    - `static func preferencesAfterReset(_ current: BookReaderPreferences) -> BookReaderPreferences` (resets typography/theme/layout/margins/alignment/transitions/furigana/writingDirection to defaults while keeping `editionViewMode` and `hideInterlinearTranslation`)
    - `static func unavailableModeMessage(isOffline: Bool, eligibleCount: Int, selectableCount: Int, fallbackReason: TaiyakuBookUnavailableReason?) -> String?`
  - `public enum TaiyakuBookHTMLGenerator`:
    - `static let scheme = "taiyaku-book"`
    - `static let messageName = "taiyakuBookEngine"`
    - `static let contentSecurityPolicy: String` (`"default-src 'none'; img-src taiyaku-book: data:; style-src 'unsafe-inline'; script-src 'none'; font-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none';"`)
    - `static func renderDocument(book: TaiyakuBookDocument, mode: BookEditionViewMode, activeEditionKey: String, companionEditionKey: String?, preferences: BookReaderPreferences, viewport: BookViewportMetrics, isVertical: Bool, schemeHost: String, hideInterlinearTranslation: Bool, reduceMotion: Bool) -> String`
    - `static func makeStyleCSS(mode: BookEditionViewMode, preferences: BookReaderPreferences, viewport: BookViewportMetrics, isVertical: Bool, hideInterlinearTranslation: Bool, reduceMotion: Bool) -> String`
    - `static func makeBridgeScript() -> String`
    - `static func renderBlockHTML(block: TaiyakuBookBlock, editionKey: String, blockIndex: Int, firstSentenceIndex: Int, schemeHost: String, isVertical: Bool, interlinearProvider: ((Int) -> String?)?) -> String` (exposed internally/publicly for footnote rendering and unit tests)

- [ ] **Step 1: Write failing unit tests for `TaiyakuBookPolicy` and `TaiyakuBookHTMLGenerator`**

In `Tests/ReaderEngineTests/TaiyakuBookPolicyTests.swift`:
- `testOfflinePerEditionGatingFallsBackWithoutClobberingPreference`: 3 EPUB editions in `book`, only 1 has `downloadState.isCompleted`, `isOffline == true`, `preferred == .compare` -> `selectableEditions.count == 1`, `effectiveViewMode == .oneEdition`, `unavailableModeMessage` mentions downloading another edition to compare offline (Review Focus #2).
- `testWideViewportThresholdMatches760pt`: `usesSideBySideColumns(.compare, viewportWidth: 760.0) == true`, `759.9 == false`, `.interlinear` at `1024.0 == false`.
- `testVerticalForcedHorizontalInCompareAndInterlinear`: Japanese RTL edition resolves vertical in `.oneEdition` + `.auto`/`.vertical`, and `false` in `.compare` and `.interlinear`.
- `testFuriganaToggleVisibleWhenEitherShownEditionIsJapanese`: active English + companion Japanese in `.compare`/`.interlinear` -> `showsFuriganaToggle == true`; active English in `.oneEdition` -> `false`.
- `testResetPreservesEditionViewModeAndHideInterlinearTranslation`: resets `theme`/`fontSize`/`lineSpacing` while keeping `.interlinear` and `hideInterlinearTranslation == true`.
- `testFallbackReasonMessages`: `.streamingNotAllowed` explains account does not permit streaming; `.endpointUnsupported` explains server does not support book alignment.

In `Tests/ReaderEngineTests/TaiyakuBookHTMLGeneratorTests.swift`:
- `testUTF16SurrogatePairsAndTrailingZeroWidthImageMark`: block text `"😀漢字"` with `italic` covering UTF-16 `0..<2`, `ruby(reading: "かんじ")` covering `2..<4`, and `image(start: 4, end: 4, image: 7, alt: "fig")` renders escaped HTML without crashing, wraps `"😀"` in `<i>`, wraps `"漢字"` in `<ruby>漢字<rt data-aside>かんじ</rt></ruby>`, and places `<img ... src="taiyaku-book://host/image/ja/7">` at the end (Review Focus #1).
- `testHTMLInjectionEscapingAndStrictCSP`: `<script>alert(1)</script>` in `block.text`, `ruby.reading`, and `figure.alt` is entity-escaped; document contains strict CSP `<meta>` with `script-src 'none'`; no `http://` or `https://` `<img src>` ever appears.
- `testCompareModeRendersAlignedRowsAndResponsiveGridCSS`: emits `.taiyaku-row` elements matching `TaiyakuBookEngine.alignedRows`, with `data-column="active"` and `data-column="companion"`, empty gap cells preserved, two-column CSS grid at `viewport.width >= 760`, stacked layout CSS at `< 760`, and figures placed inside their column cell.
- `testInterlinearRendersSharedTranslationOnceAndRespectsHideTranslation`: 2 source sentences mapping to 1 target sentence render `.taiyaku-interlinear` once after the 2nd sentence only; `hideInterlinearTranslation: true` sets `data-hidden="1"`.
- `testOneEditionFullPageFigureVerseLineAndVerticalTateChuYoko`: `figure.page == true` emits `data-page-image="1"`, `block.line == 15` emits `.taiyaku-line-num`, vertical mode wraps 2-digit ASCII numbers (`"12"`) in `.taiyaku-upright` without breaking surrounding marks, and `!showFurigana` emits `ruby rt, ruby rp { display: none; }`.

- [ ] **Step 2: Run targeted tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "TaiyakuBookPolicyTests|TaiyakuBookHTMLGeneratorTests"`
Expected: FAIL.

- [ ] **Step 3: Implement `TaiyakuBookPolicy.swift` and `TaiyakuBookHTMLGenerator.swift`**

1. Create `Sources/ReaderEngine/TaiyakuBookPolicy.swift` implementing all policy methods above.
2. Create `Sources/ReaderEngine/TaiyakuBookHTMLGenerator.swift`:
   - Slice `block.text` safely via `String.UTF16View.Index` clamped to valid `String.Index` scalar boundaries (so malformed or boundary offsets never crash, and valid surrogate-pair boundaries slice cleanly).
   - Nest marks in web's exact order: `<a data-link=...>` -> `<b>` -> `<i>` -> `<sup>` -> `<sub>` -> `<ruby>` -> `.taiyaku-upright`; emit zero-width `image` marks at their exact UTF-16 boundary (including `text.utf16.count`).
   - Build `makeStyleCSS` reusing `BookTheme` hex/RGB tokens, `BookFontFamily.cssFontFamily`, `BookMarginSize`, `BookTextAlignment`, `BookThemeCSSGenerator` horizontal/vertical paged & scroll CSS, plus Compare `.taiyaku-row` grid/stacked styles, `.taiyaku-interlinear` / `[data-hidden="1"]` muted bar styles, `[data-lit="1"]` sentence highlight tint, and `mark.taiyaku-search-hit` highlight.
   - Build `makeBridgeScript` exposing `window.__taiyakuBookBridge` (`prepare`, `computeAnchor`, `scrollToBlock`, `applyStyle`, `highlightSentencePair`, `clearSentenceHighlight`, `toggleInterlinearReveal`, `setHideTranslation`, `highlightSearchMatch`, `clearSearchHighlight`, `handleTapAt`) and posting `{ type: "ready", ... }` to `window.webkit.messageHandlers.taiyakuBookEngine`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "TaiyakuBookPolicyTests|TaiyakuBookHTMLGeneratorTests"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookPolicy.swift \
  clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookHTMLGenerator.swift \
  clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/TaiyakuBookPolicyTests.swift \
  clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/TaiyakuBookHTMLGeneratorTests.swift
git commit -m "Add TaiyakuBookPolicy and sandboxed TaiyakuBookHTMLGenerator"
```

---

### Task 5: `TaiyakuBookURLSchemeHandler` and `TaiyakuBookReaderViewController`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift:57-80`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookURLSchemeHandler.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookReaderViewController.swift`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/TaiyakuBookInteractionTests.swift`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests.swift`

**Interfaces:**
- Consumes: `TaiyakuBookDocument`, `TaiyakuBookEngine`, `TaiyakuBookPolicy`, `TaiyakuBookHTMLGenerator`, `BookContentPolicy.networkBlockRules`, `BookThemeCSSGenerator`, `BookTapZoneCalculator`, `BookScrubCoordinator`, `BookChapterBoundaryDetector`, `BookViewportMetrics`, `BookLocator`, `ReadingProgress`, `Edition`
- Produces:
  - `public struct TaiyakuBookAnchor: Sendable, Equatable { public let editionKey: String; public let blockIndex: Int; public let charOffsetInBlock: Int }`
  - `public struct TaiyakuBookSnapshot: Sendable, Equatable`: `bookTitle`, `activeEditionKey`, `activeEditionLabel`, `companionEditionKey: String?`, `companionEditionLabel: String?`, `selectableEditions: [Edition]`, `preferredViewMode: BookEditionViewMode`, `effectiveViewMode: BookEditionViewMode`, `hideInterlinearTranslation: Bool`, `blockIndex: Int`, `blockCount: Int`, `chapterTitle: String?`, `pageIndex: Int`, `pageCount: Int`, `bookProgress: Double`, `isRTL: Bool`, `isVertical: Bool`, `isActiveJapanese: Bool`, `showsFuriganaToggle: Bool`, `canGoBack: Bool`, `hasHighlightedSentencePair: Bool`
  - Pure-Swift testable helper `TaiyakuBookTapRouter` (compiled on macOS + iOS):
    - `static let tapDisambiguationDelayMs: Int = 200`
    - `static let doubleTapWindowMs: Int = 300`
    - `static let doubleTapReachPt: Double = 24.0`
    - Decides `.turnPage(forward: Bool)`, `.delayedTurnPage(forward: Bool)`, `.toggleHUD`, `.followInternalLink(editionKey: String, blockIndex: Int, isNote: Bool)`, `.openExternalURL(URL)`, `.openFigure(editionKey: String, imageIndex: Int, alt: String)`, `.toggleInterlinearReveal(sentenceIndex: Int)`, `.highlightSentencePair(editionKey: String, sentenceIndex: Int)`, `.clearSentenceHighlight`, or `.none` given tap location, viewport width, mode, layoutMode, isRTL, hit payload, and prior tap state.
  - `public typealias TaiyakuBookImageLoader = @Sendable (_ editionKey: String, _ imageIndex: Int, _ imageVersion: String?) async -> (data: Data, mimeType: String?)?`
  - `TaiyakuBookURLSchemeHandler` (`#if canImport(UIKit)`): serves `taiyaku-book://<host>/document` and `taiyaku-book://<host>/image/<editionKey>/<index>`, falling back to an inline offline placeholder SVG when `imageLoader` returns `nil`.
  - `TaiyakuBookReaderViewController` (`#if canImport(UIKit)`):
    - `init(volumeID: String, book: TaiyakuBookDocument, editions: [Edition], activeEditionKey: String, companionEditionKey: String?, isOffline: Bool, initialLocator: BookLocator?, preferences: BookReaderPreferences, imageLoader: @escaping TaiyakuBookImageLoader)`
    - Public methods: `setSystemChromeVisible(_:)`, `applyPreferences(_:)`, `setEditionViewMode(_:)`, `setHideInterlinearTranslation(_:)`, `selectActiveEdition(_:highlightLanding:)`, `selectCompanionEdition(_:)`, `swapEditions()`, `updateBookDocument(_:editions:isOffline:)`, `navigateToBlock(_:charOffset:recordBackStack:highlight:)`, `navigateBack()`, `navigateToSearchHit(_:recordBackStack:)`, `clearSearchHighlight()`, `previewScrubToBookProgress(_:)`, `scrubToBookProgress(_:)`, `applyReconciledPosition(editionKey:blockIndex:bookProgress:landAtEnd:)`, `isShowing(editionKey:blockIndex:bookProgress:isCompleted:) -> Bool`, `turnToNextPage()`, `turnToPreviousPage()`, `cleanup()`.
  - `ReconciledReaderTarget(..., blockIndex: Int? = nil)` (backward-compatible default `nil`).
    - Callbacks: `onStateChange`, `onToggleHUD`, `onProgressChange: ((ReadingProgress, Date) -> Void)?`, `onCompanionEditionChange: ((String) -> Void)?`, `onOpenFootnote: ((_ editionKey: String, _ blockIndex: Int) -> Void)?`, `onOpenFigure: ((_ editionKey: String, _ imageIndex: Int, _ alt: String) -> Void)?`, `onOpenExternalURL: ((URL) -> Void)?`, `onNotice: ((String) -> Void)?`, `onReachVolumeBoundary`, `onFirstContentReady`.

- [ ] **Step 1: Write failing tests for `TaiyakuBookTapRouter` (macOS) and `TaiyakuBookReaderViewController` (iOS Simulator)**

In `Tests/ReaderEngineTests/TaiyakuBookInteractionTests.swift`:
- `testCompareOuterThirdTapDelaysForDoubleTapSentenceHighlight`: single tap inside a Compare column near the outer third returns `.delayedTurnPage`; a second tap within `300ms` and `24pt` on a sentence returns `.highlightSentencePair` (canceling the page turn) (Review Focus #5).
- `testDoubleTapSameSentenceClearsHighlight`: when `hasHighlightedSentencePair == true` and double-tapping the same sentence or single-tapping outside, returns `.clearSentenceHighlight`.
- `testInterlinearHiddenLineTapDelaysAndTogglesReveal`: tapping a hidden `.taiyaku-interlinear` element returns `.toggleInterlinearReveal(sentenceIndex:)`; tapping a link (`note: true` vs `note: false` vs `url`) routes immediately without delay.
- `testOneEditionOuterThirdTurnsImmediatelyAndRespectsVerticalRTL`: in `.oneEdition` paged mode, outer-third tap returns `.turnPage` immediately (no delay), with left-side advancing forward in vertical RTL mode.

In `Tests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests.swift` (`#if canImport(UIKit)`):
- `testModeSwitchPreservesBlockAnchorAndEmitsActiveEditionOnly`: mounts `TaiyakuBookReaderViewController` in a test `UIWindow` at `1024x768`, jumps to block 3, switches `.oneEdition` -> `.compare` -> `.interlinear` -> `.oneEdition`, verifies canonical `blockIndex == 3` is preserved and `onProgressChange` only ever emits `activeEditionKey` with `bookLocator?.blockIndex == 3`.
- `testSwapEditionsTransfersActiveProgressOwnership`: swaps active `"en"` <-> companion `"ja"` in `.compare` mode, verifies `activeEditionKey` becomes `"ja"` and subsequent progress emission writes `"ja"` at the aligned block.

- [ ] **Step 2: Run targeted macOS unit tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuBookInteractionTests`
Expected: FAIL.

- [ ] **Step 3: Implement `TaiyakuBookURLSchemeHandler.swift` and `TaiyakuBookReaderViewController.swift`**

1. Create `Sources/ReaderEngine/TaiyakuBookURLSchemeHandler.swift` implementing `WKURLSchemeHandler` for `TaiyakuBookHTMLGenerator.scheme` (`"taiyaku-book"`), routing `/document` to the current HTML buffer (with `Cache-Control: no-store` and `Content-Security-Policy`) and `/image/<editionKey>/<index>` to `imageLoader` asynchronously (tracking active tasks and cancelling on `stopURLSchemeTask`; returning a valid `image/svg+xml` broken/offline placeholder when `imageLoader` returns `nil`).
2. Create `Sources/ReaderEngine/TaiyakuBookReaderViewController.swift`:
   - Include pure-Swift `TaiyakuBookAnchor`, `TaiyakuBookSnapshot`, and `TaiyakuBookTapRouter` outside `#if canImport(UIKit)` so macOS `swift test` compiles and tests them directly.
   - Inside `#if canImport(UIKit)`, host a sandboxed `WKWebView` (`allowsContentJavaScript = false`, `websiteDataStore = .nonPersistent()`, `WKContentRuleList` from `BookContentPolicy.networkBlockRules`, isolated `WKContentWorld` message handler `taiyakuBookEngine`).
   - Support both `.scroll` (`UIScrollViewDelegate` tracking visible `(blockIndex, charOffsetInBlock)`) and `.paged` (horizontal/vertical CSS columns, swipe pan gesture + Slide/Fade/Instant transitions, `CADisplayLink` or `UIView.animate` settling).
   - Maintain canonical `currentAnchor: TaiyakuBookAnchor` across mode switches, `viewDidLayoutSubviews` (debounced via `BookResizeDebounceState`), font/theme live CSS updates, and `updateBookDocument(...)` background ETag refreshes.
   - Emit `ReadingProgress` with `editionKey: activeEditionKey`, `pageIndex: blockIndex`, `totalPages: activeEdition.blocks.count`, `isCompleted: isAtBookEnd`, and `bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: progress, blockIndex: blockIndex, charOffsetInBlock: charOffset)` through `BookProgressReportGate`.
   - Maintain `backStack: [TaiyakuBookAnchor]` (capped at 20) for internal links and **Go to note**.

- [ ] **Step 4: Run macOS unit tests and Simulator `ReaderOnScreenTests`**

Run:
- `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuBookInteractionTests`
- `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -parallel-testing-enabled NO -only-testing:ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests CODE_SIGNING_ALLOWED=NO` (from `clients/ios/Packages/TaiyakuKit`)
Expected: PASS on both.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/MangaReaderView.swift \
  clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookURLSchemeHandler.swift \
  clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookReaderViewController.swift \
  clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/TaiyakuBookInteractionTests.swift \
  clients/ios/Packages/TaiyakuKit/Tests/ReaderOnScreenTests/TaiyakuBookReaderOnScreenTests.swift
git commit -m "Add TaiyakuBookURLSchemeHandler and TaiyakuBookReaderViewController"
```

---

### Task 6: `TaiyakuBookReaderView` Chrome, Sheets, Search, and `BookReaderView` Fallback Note

**Files:**
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookSearchController.swift`
- Create: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookReaderView.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift:190-370,1646-1695`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/TaiyakuBookSearchControllerTests.swift`

**Interfaces:**
- Consumes: `TaiyakuBookReaderViewController`, `TaiyakuBookEngine`, `TaiyakuBookPolicy`, `TaiyakuBookHTMLGenerator`, `TaiyakuBookSnapshot`, `TaiyakuBookImageLoader`, `BookReaderPreferences`, `ServerPositionOffer`, `ReaderPositionProbe`, `EndOfVolumeCoordinator`, `TaiyakuDesign` tokens & glass modifiers
- Produces:
  - `public final class TaiyakuBookSearchController` (`@MainActor @Observable`, cross-platform): `query`, `hits: [TaiyakuBookSearchHit]`, `activeHitIndex: Int?`, `isSearching: Bool`, `isQueryTooShort: Bool`, `update(editionKey:blocks:)`, `setQuery(_:)`, `selectHit(at:)`, `step(delta:)`, `clear()`.
  - `public struct TaiyakuBookReaderView: View` (`#if canImport(UIKit)`):
    - `init(volume: Volume, book: TaiyakuBookDocument, editions: [Edition], activeEditionKey: String, initialCompanionEditionKey: String?, isOffline: Bool, initialLocator: BookLocator?, isActiveSession: Bool, managesStatusBar: Bool, initialPreferences: BookReaderPreferences, reconciledTarget: ReconciledReaderTarget?, serverPositionOffer: ServerPositionOffer?, positionProbe: ReaderPositionProbe?, currentVolumeShortLabel: String?, nextVolumeHint: NextVolumeHint?, previousVolumeHint: PreviousVolumeHint?, imageLoader: @escaping TaiyakuBookImageLoader, onProgressChange: ((ReadingProgress, Date) -> Void)?, onPreferencesChange: ((BookReaderPreferences) -> Void)?, onCompanionEditionChange: ((String) -> Void)?, onActiveEditionChange: ((String) -> Void)?, onAdvanceToNextVolume: (() -> Void)?, onRetreatToPreviousVolume: (() -> Void)?, onFirstContentReady: (() -> Void)?, onHUDVisibilityChange: ((Bool) -> Void)?, onDismiss: (() -> Void)?)`
  - `BookReaderView.init(..., bookModeUnavailableMessage: String? = nil, ...)` — displays `bookModeUnavailableMessage` as a subtle footer/callout inside `BookEditionSwitcherSheet` when non-nil (default `nil` so existing callers need no changes).

- [ ] **Step 1: Write failing tests for `TaiyakuBookSearchController`**

In `Tests/ReaderEngineTests/TaiyakuBookSearchControllerTests.swift`:
- `testSearchControllerRespectsMinimumQueryLengthAndStepsHits`: 1-char Latin query sets `isQueryTooShort == true` and clears hits; 1-char Japanese query runs search and populates `hits`; `step(delta: 1)` and `step(delta: -1)` wrap cleanly across hits.
- `testSearchControllerReRunsOnEditionChange`: calling `update(editionKey:blocks:)` with a new active edition recomputes hits for the active query against the new edition's blocks.

- [ ] **Step 2: Run targeted tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuBookSearchControllerTests`
Expected: FAIL.

- [ ] **Step 3: Implement `TaiyakuBookSearchController`, `TaiyakuBookReaderView`, and `BookReaderView` fallback message**

1. Create `Sources/ReaderEngine/TaiyakuBookSearchController.swift` (cross-platform, 150ms debounce with immediate test helper or `searchImmediately()`).
2. Create `Sources/ReaderEngine/TaiyakuBookReaderView.swift` (`#if canImport(UIKit)`):
   - Follow `BookReaderView`'s exact `TaiyakuGlassGroup` / `.taiyakuGlassSurface(..., role: .regularChrome, interactive: true)` Liquid Glass conventions, adaptive iPad trailing 360pt `Aa` card and 340pt docked Search panel, keyboard shortcuts (`⌘F`, `⌘G`, `⇧⌘G`), `ServerPositionOffer`, minimal footer, and `EndOfVolumeCoordinator`.
   - **Top HUD Edition Menu**: single labelled `Menu` exposing:
     - Mode section: `One edition`, `Compare editions`, `Interlinear` (disabling Compare & Interlinear when `selectableEditions.count < 2`, showing `TaiyakuBookPolicy.unavailableModeMessage(...)` caption when restricted).
     - `Hide translation` toggle when `effectiveViewMode == .interlinear`.
     - Swap button (`Swap Editions`, `arrow.left.arrow.right`) when comparing or interlinear.
     - Active edition picker (and Companion edition picker when `selectableEditions.count >= 3` or in Interlinear).
   - **Compare Column Header Bar**: rendered directly under Top HUD **only when `bridge.showHUD && effectiveViewMode == .compare`**, showing active edition picker on the left column, center swap button (`arrow.left.arrow.right`), and companion edition picker on the right column (collapsing cleanly on narrow viewports).
   - **Transient Back Button**: shown in Top HUD whenever `snapshot.canGoBack` is true.
   - **`Aa` Settings Sheet**: all 8 themes, 13 fonts, font size, line spacing, margins, alignment, layout (`Paged`/`Scroll`), transitions; `Show Furigana` gated by `snapshot.showsFuriganaToggle`; `Writing Direction` shown only when `effectiveViewMode == .oneEdition && snapshot.isActiveJapanese`; `Two Columns on Wide Screens` disabled with `TaiyakuBookPolicy.twoColumnDisabledReason(mode:)` when in Compare/Interlinear; `Reset` calls `TaiyakuBookPolicy.preferencesAfterReset`.
   - **Footnote Popup Sheet (`TaiyakuBookFootnoteSheet`)**: compact `.medium` detent sheet displaying the target block's rendered text (with ruby/emphasis/inline images and clickable nested links) and a **Go to note** button that dismisses and navigates via `navigateToBlock(..., recordBackStack: true, highlight: true)`.
   - **Full-Screen Figure Sheet (`TaiyakuBookFigureSheet`)**: displays the loaded image with pinch-to-zoom, alt text caption when non-empty, and Close button.
   - **TOC Sheet**: displays `TaiyakuBookEngine.contents(of:)` with active chapter highlighted and jumps via `navigateToBlock(..., recordBackStack: true, highlight: false)`.
3. In `Sources/ReaderEngine/BookReaderView.swift`: add optional `bookModeUnavailableMessage: String? = nil` parameter and render it inside `BookEditionSwitcherSheet` when present.

- [ ] **Step 4: Run macOS tests and verify iOS Simulator package build**

Run:
- `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuBookSearchControllerTests`
- `xcodebuild build -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' CODE_SIGNING_ALLOWED=NO` (from `clients/ios/Packages/TaiyakuKit`)
Expected: PASS / BUILD SUCCEEDED.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookSearchController.swift \
  clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/TaiyakuBookReaderView.swift \
  clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/BookReaderView.swift \
  clients/ios/Packages/TaiyakuKit/Tests/ReaderEngineTests/TaiyakuBookSearchControllerTests.swift
git commit -m "Add TaiyakuBookReaderView UI and EPUBArchive fallback notice"
```

---

### Task 7: `AppRouter` `/book`-First Integration, Pinning, Fallback, Sync, and Docs

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift` (book cache init, download pinning hook, `clearImageCache`, `storeSource`, `deleteSource`, `deleteDownload`/`deleteDownloads`, `ReaderPresentationView` `/book` open + background ETag revalidation + `EPUBArchive` fallback + exact `blockIndex` progress sync & conflict offers)
- Modify: `clients/ios/README.md`
- Create Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/TaiyakuBookIntegrationTests.swift`

**Interfaces:**
- Consumes: `BookCacheStore`, `DownloadManager.setPostVerificationHook`, `TaiyakuClient.fetchBook`, `TaiyakuClient.fetchBookImageData`, `TaiyakuBookEngine`, `TaiyakuBookPolicy`, `TaiyakuBookReaderView`, `ReaderLayoutStore` (`saveCompanionEditionKey`/`fetchCompanionEditionKey`)
- Produces:
  - `AppEnvironment.bookCacheStore: BookCacheStore` (pinned under `downloads/BookPinned`, streamed under `<Caches>/BookCache`)
  - `AppEnvironment.loadTaiyakuBookForReader(volume:source:) async -> TaiyakuBookLoadOutcome` (`.loaded(book:fromCache:isOffline:)`, `.fallback(reason: TaiyakuBookUnavailableReason?, errorMessage: String?)`)
  - `AppEnvironment.revalidateTaiyakuBook(volume:source:) async -> TaiyakuBookDocument?` (sends `If-None-Match`; updates pinned/streamed cache on `200`, returns updated `TaiyakuBookDocument`; returns `nil` on `304` or offline)
  - `AppEnvironment.loadTaiyakuBookImage(volume:source:editionKey:imageIndex:imageVersion:) async -> (data: Data, mimeType: String?)?` (checks `BookCacheStore`, fetches on demand via `TaiyakuClient.fetchBookImageData` when online and caches into streamed/pinned tier)
  - `AppEnvironment.pinTaiyakuBookForDownload(record:mediaKind:) async -> DownloadPostVerificationOutcome` (fetches `/book` + all images referenced by `record.editionKey`'s blocks & figures into pinned tier; skips cleanly on `403`/`404` returning `.completed`; retries once on transient error and returns `.failed(...)` if `/book` JSON cannot be pinned on a streaming account)

- [ ] **Step 1: Write failing integration tests in `Tests/AppUITests/TaiyakuBookIntegrationTests.swift`**

Using `AppUITestURLProtocol` (no loopback sockets):
- `testDownloadPinningPinsBookAndImagesAndSkipsCleanlyOn403And404`:
  1. Streaming server (`200` on `/book` and `/book/images/{i}`): completing an EPUB download pins `book.json` and that edition's referenced images into `BookCacheStore`'s pinned tier.
  2. Download-only server (`403` on `/book`) and older server (`404` on `/book`): hook skips cleanly and `.epub` download still completes (Review Focus #3).
- `testOpenTaiyakuBookServesCachedImmediatelyAndRevalidatesETag`: pre-populated cached `/book` with `etag: "\"v1\""` returns immediately from disk; background revalidation sends `If-None-Match: "v1"`, handles `304` (no write) and `200` (updates cache and returns new document).
- `testOfflineOpenEnforcesPerEditionGatingAndFallsBackWhenUnpinned`:
  1. Offline with pinned `/book` and 1 downloaded edition -> loads `.loaded(isOffline: true)` so `TaiyakuBookPolicy` restricts to that 1 edition (Review Focus #2).
  2. Offline with downloaded `.epub` but no pinned `/book` -> returns `.fallback(...)` so `ReaderPresentationView` falls back to `EPUBArchive`.
- `testClearCacheKeepsPinnedBookWhileSourceEditAndDeletePurgeBoth`: calls `environment.clearImageCache()` -> streamed book cache removed, pinned book remains; `storeSource` (URL/credential change) and `deleteSource` remove both pinned and streamed book caches (Review Focus #4).
- `testProgressSaveUsesExactBlockIndexAndProgressRevision`: saving progress from `TaiyakuBookReaderView` with `BookLocator(..., blockIndex: 17)` and `isCompleted: true` sends `PUT /api/works/{work}/progress` with `slot == 17`, `at == nil`, and `end == { kind: "epub", revision: edition.progressRevision }`.
- `testCrossEditionServerOfferTranslatesBlockViaBookEngineCounterpart`: receiving a `ServerPositionOffer` for edition `"ja"` at `slot: 5` while reading `"en"` translates to the exact counterpart block in `"en"` via `TaiyakuBookEngine.counterpart`.

- [ ] **Step 2: Run targeted tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter TaiyakuBookIntegrationTests`
Expected: FAIL.

- [ ] **Step 3: Implement `AppRouter` integration and update `clients/ios/README.md`**

1. In `Sources/AppUI/AppRouter.swift`:
   - Initialize `bookCacheStore` in `AppEnvironment.init` (pinned root under `downloadsDirectory/BookPinned`, streamed root under `<Caches>/BookCache`) and register `downloadManager.setPostVerificationHook` calling `pinTaiyakuBookForDownload`.
   - Enforce `bookCacheStore.enforceStreamedLimit(defaultEPUBCacheLimitBytes)` after writing streamed entries.
   - Hook `bookCacheStore.unpinEdition` into `deleteDownload` / `deleteDownloads`; hook `bookCacheStore.clearStreamedCache()` into `clearImageCache()`; hook `bookCacheStore.removeAll(forSourceID:)` into `storeSource` (on URL/kind/credential change) and `deleteSource`.
   - In `ReaderPresentationView`:
     - For `.taiyaku` EPUB sessions, load `/book` via `loadTaiyakuBookForReader` (returning immediately from disk if cached and spawning background `revalidateTaiyakuBook` to call `updateBookDocument` on `200`).
     - When `/book` loads, render `TaiyakuBookReaderView`, wiring `initialCompanionEditionKey`, `onCompanionEditionChange` (via `saveCompanionEditionKey`), `imageLoader` (via `loadTaiyakuBookImage`), `serverPositionOffer`, `positionProbe`, and exact-`blockIndex` `onProgressChange` (passing `bookEdition.progressRevision` for `end` observation).
     - When `/book` returns `.fallback(reason:...)`, open via existing `loadInitialBookArchive()` + `BookReaderView(..., bookModeUnavailableMessage: ...)` transparently.
     - Keep `.opds` and `.local` EPUBs on the untouched `EPUBArchive` + `BookReaderView` path.
   - Update `TaiyakuClient` / `AppRouter` progress `PUT` helper so whenever `progress.bookLocator?.blockIndex` is non-nil, `slot` uses that exact integer directly rather than multiplying `bookProgress` by `totalPages`.
   - Update `ReconciledOfferDestination` / `acceptOfferedPosition` so cross-edition book offers translate `blockIndex` via `TaiyakuBookEngine.counterpart` when `/book` is loaded.
2. Update `clients/ios/README.md` to document the EPUB `/book`-first engine, `Compare editions`, `Interlinear` (with `Hide translation`), offline pinning, and `EPUBArchive` fallback.

- [ ] **Step 4: Run full verification suite**

Run:
1. `pnpm --dir web exec vitest run --project node tests/contracts.test.ts`
2. `swift test --package-path clients/ios/Packages/TaiyakuKit`
3. `TAIYAKU_RUN_PROGRESS_PROBES=1 swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'ProgressFuzz|YSeqSuite'`
4. From `clients/ios/Packages/TaiyakuKit`:
   `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -parallel-testing-enabled NO -only-testing:ReaderOnScreenTests CODE_SIGNING_ALLOWED=NO`
5. XcodeGen + Simulator app builds:
   `xcodegen generate --spec clients/ios/project.yml`
   `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build`
   `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build`
6. Hand-mutate at least one critical invariant per new test suite (per `AGENTS.md`) and verify the test fails before restoring.

Expected: All tests pass and both Simulator builds succeed.

- [ ] **Step 5: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift \
  clients/ios/Packages/TaiyakuKit/Tests/AppUITests/TaiyakuBookIntegrationTests.swift \
  clients/ios/README.md
git commit -m "Wire iOS EPUB /book-first reader, offline pinning, and fallback"
```
