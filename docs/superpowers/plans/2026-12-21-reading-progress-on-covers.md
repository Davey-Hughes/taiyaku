# Reading Progress on Covers Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close O132: a reading-progress line on part-read covers and place words in Continue, a "N read" count on series tiles, Continue's Off / Covers / Progress setting and a Reading progress View checkbox, on the web and on iOS.

**Architecture:** The server works out each part-read work's place (page and percent) the way the reader does, from the newest position `finished.rs` already resolves, and sends it on `WorkCard` as `place`. A book's percent needs its character-weighted block offsets, which the scan now stores. The web draws the line and words from `place`; iOS draws them from its own reader's figures and falls back to the server's `place` where it holds no position. One contract holds the words for both clients.

**Tech Stack:** Rust (`taiyaku-core`, `taiyaku-read`, `taiyaku-library`, `taiyaku-serve`, SQLite migrations), TypeScript/React/Vitest (node, jsdom, browser projects), Swift/SwiftUI/SwiftPM/GRDB (`TaiyakuKit`), shared JSON contract `docs/contracts/browse-terminology.json`.

**Spec:** [docs/superpowers/specs/2026-12-21-reading-progress-on-covers-design.md](../specs/2026-12-21-reading-progress-on-covers-design.md)

**Pull requests:** Tasks 1-6 are the first PR, on `o132-reading-progress`, titled "Show reading progress on library covers (closes O132)". Tasks 7-9 are the second, on a branch from `main` after the first merges, titled "Show reading progress on iOS covers". iOS reads the server's `place` (Task 8), so the order matters.

## Global Constraints

- The line: 2 px (2 pt on iOS) at the foot of the cover box, inside it; accent fill (`var(--accent)`, `TaiyakuTheme.accent`) as wide as the percent, at least 4 px; track and a 1 px (1 pt) edge above it in the page's colour at 80 % (`color-mix(in srgb, var(--bg) 80%, transparent)`). Only part-read works carry one: never an unread, finished or suggested ("Up next") work.
- Words, exactly: "Vol. 4 · 62%", "Vol. 3 · page 19", "Vol. 2 · Up next", "45%" (no volume number), "5 volumes · 2 read", "5 volumes" at zero read. The joiner is " · " (U+00B7 with a space each side).
- The percent is the reader's own: a comic's is `Math.round(((slot + 1) / slotCount) * 100)` over the opening edition's slots as the account sees them (`web/src/modules/readouts.ts` `positionLine`), a book's is `Math.round((starts[block] / starts[n]) * 100)` over cumulative UTF-16 block lengths (`web/src/book.ts` `starts`, `through`). Rust computes the same in the same order: `(((slot + 1) as f64 / total as f64) * 100.0).round()`. A comic's page is `slots[i].page + 1` in the account's numbering (`readouts.ts:575`).
- Defaults: `continueStrip` `'progress'`, `readingProgress` `true`. A stored `true` reads as `'progress'`, `false` as `'off'`.
- `browse::tests::home_costs_the_same_number_of_statements_however_many_works_it_lists` passes unchanged.
- No badge, dot or corner mark on the art. Continue's row pitch, fade and line, and every card's height, do not change.
- Say "directory", never "folder"; `node scripts/check-comments.mjs` passes (no history markers in added comments). Hand-mutate each new assertion once and watch it fail (docs/ci.md, "Hand-mutation, and the two ways it lies").
- Each PR ends on a full `scripts/check-all.sh`; quote its last line.

## Review Focus

- **An account that sees only some members of an edition:** the page and percent come from the narrowed edition, and a position in a hidden member gives no place, never a figure from the full edition (Task 2, `place_follows_the_narrowed_edition`).
- **A book scanned before this change** has no block offsets until its next count: it shows no line and no percent, never 0 % or a block-count guess (Tasks 1 and 2, `a_book_without_offsets_has_no_place`).
- **Preferences stored by today's app:** a boolean `continueStrip` in local storage and in the `taiyaku_display` cookie still loads, on the web and on the server's first page (Task 4).
- **A right-to-left comic with a joined spread:** the page is the one the reader shows for either half, and the percent counts the spread as two slots (Task 2, `place_counts_a_spread_as_two_slots_right_to_left`).
- **An iOS volume with both a local position and a server place:** the device's own figure wins; the server's is used only when the device holds none (Task 8, `testLocalProgressBeatsServerPlace`).

---

## First PR: server and web

### Task 1: Store a book's block offsets at scan

**Files:**
- Create: `crates/taiyaku-library/src/schema/055_block_starts.sql`
- Modify: `crates/taiyaku-library/src/scan.rs` (`struct Count` ~4070, `pages_of` ~4120, the `scan_entry` INSERT and UPDATE sites ~3881-3970 and their `held_*` variants)
- Modify: `crates/taiyaku-library/src/import.rs:1140` (the `member` INSERT) and wherever `member.pages` is refreshed from `scan_entry.pages`
- Modify: `crates/taiyaku-read/src/pages.rs:46` (`reader_signature` for `epub-reflow`)
- Test: `crates/taiyaku-library/src/scan` tests beside the existing `pages_of` tests; `crates/taiyaku-read/src/pages/tests.rs:1635`

**Interfaces:**
- Produces: nullable `BLOB` column `block_starts` on `scan_entry` and on `member`, set for EPUB entries only: little-endian `u32` values, `n + 1` of them for `n` blocks, `starts[0] = 0`, `starts[i + 1] = starts[i] + blocks[i].text.encode_utf16().count()`. `pub(crate) fn decode_block_starts(blob: &[u8]) -> Option<Vec<u32>>` in `scan.rs` (`None` when the length is not a multiple of 4 or is under 8).

- [ ] **Step 1: Write the failing tests.** `scan_stores_utf16_block_starts_for_an_epub`: scan a generated EPUB whose blocks are "ab", "日本", "😀" and assert `member.block_starts` decodes to `[0, 2, 4, 6]` (the emoji is two UTF-16 units). `a_comic_has_no_block_starts`: a CBZ's member has `NULL`. `an_existing_book_gets_offsets_after_its_recount`: a library scanned under `epub-reflow:v1` (member already present, column `NULL`) gets its starts on the next scan, so `places` can read them. `a_recount_keeps_positions_and_finished_states`: the same rescan leaves the book's `progress` rows, end observations and finished state as they were. In `pages/tests.rs`, `reader_signature("epub-reflow")` becomes `Some("epub-reflow:v2")`.
- [ ] **Step 2: Run them and watch them fail.** `cargo test -p taiyaku-library block_starts` and `cargo test -p taiyaku-read reader_signature`.
- [ ] **Step 3: Implement.** `055_block_starts.sql` adds both columns. `Count` gains `block_starts: Option<Vec<u8>>`, filled in `pages_of` from the `book.blocks` it already holds; thread it through every `scan_entry` write and into `member` wherever `pages` goes. Bump the signature to `epub-reflow:v2` so the next scan recounts every EPUB and fills the column.
- [ ] **Step 4: Run the tests and see them pass,** then `cargo test -p taiyaku-library` to catch the migration count and schema snapshot tests.
- [ ] **Step 5: Commit** "Store a book's block offsets at scan".

### Task 2: Put each part-read work's place on its card

**Files:**
- Modify: `crates/taiyaku-library/src/finished.rs` (`Newest` ~263, `newest_positions_for` ~355, `members_of` ~134; new `places`)
- Modify: `crates/taiyaku-library/src/browse.rs` (`WorkCard` ~220, `works_of` ~1579, after `positions` and `done` ~1641)
- Modify: `crates/taiyaku-serve/src/library_api.rs` (`work_json` ~73, beside `cleared` ~113)
- Test: `crates/taiyaku-library/src/finished/tests.rs`, `crates/taiyaku-library/src/browse/tests.rs`, `crates/taiyaku-serve` library API tests

**Interfaces:**
- Consumes: `block_starts` and `decode_block_starts` (Task 1).
- Produces: `pub struct Place { pub page: u32, pub percent: u8 }` in `browse.rs`; `WorkCard.place: Option<Place>`; `pub(crate) fn places(conn: &Connection, account: &Account, newest: &HashMap<i64, Newest>, works: &[i64]) -> Result<HashMap<i64, Place>, String>` in `finished.rs`; `Newest` gains `slot: i64`. JSON: `"place": {"page": 19, "percent": 40}` on a work only when it has one.

- [ ] **Step 1: Write the failing tests** in `finished/tests.rs`:
  - `place_counts_a_spread_as_two_slots_right_to_left`: a 10-page right-to-left comic with pages 4-5 joined; a position on either half of the spread gives `page` 5 or 6 as `readouts.ts` would (assert the values `Edition::slots(reading)` yields) and `percent` `round((slot + 1) / 11 * 100)`.
  - `place_follows_the_narrowed_edition`: an account that sees members 1 and 3 of three; a position in member 3 gives the page and percent of the narrowed edition; a position in member 2 gives no place.
  - `a_book_place_weights_by_characters`: block starts `[0, 10, 10, 90, 100]`, position on block 3, `percent` 90; on block 0, `percent` 0.
  - `a_book_without_offsets_has_no_place`: `block_starts` `NULL`, no place.
  - `no_place_when_another_edition_opens`: the newest position is in an edition the account can no longer open, so `opens` names another; no place.
  In `browse/tests.rs`: `home_sends_a_place_for_part_read_works_only`: a part-read, a finished and a suggested next volume in Continue; only the part-read card has `place`. In `library_api.rs`'s tests: `work_json_carries_place_only_when_part_read` asserts `"place": {"page": .., "percent": ..}` and its absence.
- [ ] **Step 2: Run and watch them fail:** `cargo test -p taiyaku-library place`.
- [ ] **Step 3: Implement `places`.** One `layouts_of` call per `MARK_BATCH` chunk, as `finished()` does. For each work with a newest position that is not finished: resolve the slot with `crate::state::resolve_position` (`state.rs:893`), using the new `Newest.slot` as its stored clamp; when members are hidden, `Narrowed::new` then `slot_from_full` (`taiyaku-core/src/narrow.rs`), dropping `Hidden` and `Outside`. Comics: page and percent per Global Constraints. Books: percent from the concatenated starts of the visible members in edition order, page `block + 1`. Read `block_starts` in `members_of`'s existing SELECT. Fill `WorkCard.place` in `works_of` only for works not in `done`, and only when the edition that opens (`opens_by_work`) is the newest position's edition.
- [ ] **Step 4: Run the new tests, then `cargo test -p taiyaku-library browse::tests::home_costs`** and see it pass unchanged.
- [ ] **Step 5: Commit** "Send each part-read work's place on its card".

### Task 3: One set of words for both clients

**Files:**
- Modify: `docs/contracts/browse-terminology.json`, `docs/contracts/README.md` (its row for the file)
- Modify: `web/src/browseTerminology.ts`, `web/src/library.ts` (`WorkCard.place`)
- Test: `web/tests/contracts.test.ts` (beside the `browse-terminology` cases ~591)

**Interfaces:**
- Produces: `place?: { page: number; percent: number }` on the web `WorkCard`; in `browseTerminology.ts`: `placeWords(place: { page: number; percent: number } | undefined, book: boolean, upNext: boolean): string | null`, `continueCaption(volume: number | null, end: number | null, words: string | null): string`, `seriesCaption(works: number, finished: number, showRead: boolean): string`. iOS implements the same three in Task 7.

- [ ] **Step 1: Add the cases** (the words are the spec's, verbatim):

```json
"placeWords": [
  { "book": true, "percent": 62, "page": 124, "expected": "62%" },
  { "book": false, "percent": 40, "page": 19, "expected": "page 19" },
  { "book": false, "upNext": true, "expected": "Up next" },
  { "book": true, "expected": null }
],
"continueCaptions": [
  { "volume": 4, "words": "62%", "expected": "Vol. 4 · 62%" },
  { "volume": 3, "words": "page 19", "expected": "Vol. 3 · page 19" },
  { "volume": 2, "words": "Up next", "expected": "Vol. 2 · Up next" },
  { "volume": 1, "end": 3, "words": "page 3", "expected": "Vol. 1–3 · page 3" },
  { "volume": null, "words": "45%", "expected": "45%" },
  { "volume": 4, "words": null, "expected": "Vol. 4" },
  { "volume": null, "words": null, "expected": "" }
],
"seriesReadCounts": [
  { "count": 5, "finished": 2, "expected": "5 volumes · 2 read" },
  { "count": 5, "finished": 0, "expected": "5 volumes" },
  { "count": 1, "finished": 1, "expected": "1 volume · 1 read" },
  { "count": 5, "finished": 5, "expected": "5 volumes · 5 read" }
]
```

  and three `contracts.test.ts` loops feeding them to the three functions (`seriesCaption(count, finished, true)`; one more assertion that `showRead: false` gives `volumeCount(count)`).
- [ ] **Step 2: Run and watch them fail:** `pnpm -C web exec vitest run --project node tests/contracts.test.ts`.
- [ ] **Step 3: Implement the three functions,** `continueCaption` on top of the existing `volumeWords`.
- [ ] **Step 4: Run the test and see it pass.**
- [ ] **Step 5: Commit** "Share the place and read-count words between clients".

### Task 4: Continue's three-way setting and the Reading progress checkbox

**Files:**
- Modify: `web/src/browseModule.ts` (`BrowsePrefs` ~104, defaults ~151-160, `options` ~162, `fieldLabels` ~171, `loadBrowsePrefs` ~188; `optionWords` as `web/src/modules/layout.ts:35` declares it)
- Modify: `web/src/documentPreferences.ts` (`LibraryPresentation` ~16, `libraryPresentation` ~32-41)
- Modify: `crates/taiyaku-serve/src/document.rs` (`DocumentPresentation` ~32-41, the `continue_strip` use ~454)
- Test: `web/tests/browseModule.test.ts`, `web/tests/ViewMenu.test.tsx`, `web/tests/documentHydration.test.tsx`, `web/tests/document.browser.test.tsx` (~427), `crates/taiyaku-serve/src/document/tests.rs` (~42, 375-422, 844-937); fixtures in `main.test.tsx`, `prefs.test.ts`, `renderWorker.test.ts`

**Interfaces:**
- Produces: `continueStrip: 'off' | 'covers' | 'progress'` and `readingProgress: boolean` on `BrowsePrefs` and `LibraryPresentation`; Rust `pub enum ContinueStrip { Off, Covers, Progress }` (kebab-case strings, and `true`/`false` accepted as `Progress`/`Off`), `DocumentPresentation.continue_strip: ContinueStrip`, `DocumentPresentation.reading_progress: bool` (`#[serde(default = ...)]` true). The cookie stays `version: 2`.

- [ ] **Step 1: Write the failing tests.** `browseModule.test.ts`: stored `{continueStrip: true}` loads as `'progress'`, `false` as `'off'`, `'covers'` as `'covers'`, anything else as the default; `readingProgress` defaults to `true`. `ViewMenu.test.tsx`: the Library's View rows include `['Continue strip', 'select', ['Off', 'Covers', 'Progress']]` and `['Reading progress', 'checkbox', []]` (update `Library.test.tsx:2901`'s expected list the same way); the Series page's rows include Reading progress. `document/tests.rs`: a cookie with `"continueStrip": true` and one with `"covers"` both parse; `library_links_continue_only_titles_when_the_strip_is_drawn` covers all three values (`Off` links none).
- [ ] **Step 2: Run and watch them fail:** `pnpm -C web exec vitest run --project node tests/browseModule.test.ts`, `pnpm -C web exec vitest run --project jsdom tests/ViewMenu.test.tsx tests/Library.test.tsx`, `cargo test -p taiyaku-serve document`.
- [ ] **Step 3: Implement.** `continueStrip` gets `options` and `optionWords` (`Off`, `Covers`, `Progress`); `readingProgress` joins `LIBRARY_VIEW` (`web/src/Library.tsx:116`) and `SERIES_VIEW` (`web/src/Series.tsx:59`) with `fieldLabels` "Reading progress". Every `prefs.continueStrip` truthiness read (`Library.tsx` ~412, ~503) becomes `!== 'off'`. Rust gates the Continue titles at ~454 on `!= ContinueStrip::Off`.
- [ ] **Step 4: Run the tests and see them pass;** fix the fixtures that carry `continueStrip: true`.
- [ ] **Step 5: Commit** "Make Continue's strip Off, Covers or Progress, and add Reading progress".

### Task 5: Draw the line, the words and the read count

**Files:**
- Create: `web/src/ReadLine.tsx`
- Modify: `web/src/Library.tsx` (`ContinueCard` ~139-155 and its docblock), `web/src/VolumeTile.tsx` (`VolumeCover` ~43), `web/src/SeriesGrid.tsx` (series tile caption ~169), `web/src/Series.tsx` (volume list ~464-482), `web/src/styles/library.css` (beside `.cover-box` ~899)
- Test: `web/tests/Library.test.tsx` (Continue cards ~2520-2757), `web/tests/SeriesGrid.test.tsx`, `web/tests/Series.test.tsx`, `web/tests/Library.continue.browser.test.tsx`, `web/tests/documentRender.test.ts`

**Interfaces:**
- Consumes: `WorkCard.place` and the three word functions (Task 3); `continueStrip`, `readingProgress` (Task 4).
- Produces: `ReadLine({ percent, spoken }: { percent: number; spoken: boolean })`, a `span.read-line` with `--read`; with `spoken` it is `role="img"` labelled "N% read", otherwise `aria-hidden`.

- [ ] **Step 1: Write the failing tests.** jsdom, `Library.test.tsx`: under Progress a part-read book's card reads "Vol. 4 · 62%" and holds one hidden `.read-line` with `--read: 62%`; a comic's reads "Vol. 3 · page 19"; a suggestion's reads "Vol. 2 · Up next" with no line; under Covers the same cards read "Vol. 4" etc. with no line; under Off there is no strip. `SeriesGrid.test.tsx`: a part-read book tile has a `.read-line` labelled "62% read" with Reading progress on and none with it off; a series tile reads "5 volumes · 2 read" on and "5 volumes" off. `Series.test.tsx`: a part-read volume tile has its line. `documentRender.test.ts`: the rendered library holds the Continue caption and line, so the first page matches hydration. Browser, `Library.continue.browser.test.tsx`: `continue_lines_share_one_height`: a row with a 2:3 and a 3:2 cover image and a missing cover, all part-read; every `.read-line`'s bottom equals its cover box's bottom and all are equal, each 2 px high with a 1 px edge (`box-shadow`), and the cards' heights equal those of the same row with Covers.
- [ ] **Step 2: Run and watch them fail:** `pnpm -C web exec vitest run --project jsdom tests/Library.test.tsx tests/SeriesGrid.test.tsx tests/Series.test.tsx`, `pnpm -C web exec vitest run --project browser tests/Library.continue.browser.test.tsx`, `pnpm -C web exec vitest run --project node tests/documentRender.test.ts`.
- [ ] **Step 3: Implement.** `ContinueCard` wraps its `Cover` in `span.cover-box` with an unspoken `ReadLine` when the setting is Progress and the card has a `place` and is not a suggestion; its `.meta` is `continueCaption`. `VolumeCover` draws a spoken `ReadLine` when Reading progress is on, the work has a `place`, and the edition shown is the one that opens. The series tile's `.meta` is `seriesCaption(s.works, s.finished ?? 0, readingProgress)`. CSS per Global Constraints; the `i` button (`.panel-open`) stays above the line.
- [ ] **Step 4: Run the tests and see them pass.**
- [ ] **Step 5: Commit** "Draw reading progress on covers and in Continue".

### Task 6: Docs, status and the gate

**Files:**
- Modify: `docs/guide/reading.md` (the View sentence ~127-130; Continue in Select mode ~132-156), `docs/status.md` (O132's row, the closed sentence and counts; a new row)

- [ ] **Step 1: Update the guide:** what the line and the words mean, that a suggested volume says "Up next" and why marking it unread leaves it there, Continue strip's three choices and Reading progress.
- [ ] **Step 2: Close O132 and open the iOS item** per AGENTS.md "Open items": O132's row says what was done and that iOS follows in the next PR; a new row, "iOS's Continue suggests no next volume", citing the spec's Non-goals; update every count and the closed sentence.
- [ ] **Step 3: Run `scripts/check-all.sh`** to a log in the scratch directory and quote its last line; read failures against `main`'s before calling one a regression.
- [ ] **Step 4: Run the branch against a real library** (AGENTS.md, Pull requests): a part-read comic with spreads, a part-read EPUB after its recount, a narrowed account, and both themes; the line's percent matches the reader's for each.
- [ ] **Step 5: Commit** "Describe reading progress on covers, and close O132".

## Second PR: iOS

`P` is `clients/ios/Packages/TaiyakuKit/Sources/`, `T` is `clients/ios/Packages/TaiyakuKit/Tests/`. Run with `swift test --package-path clients/ios/Packages/TaiyakuKit --filter <name>`.

### Task 7: The shared words on iOS

**Files:**
- Modify: `P/AppUI/LibraryView.swift` (`VolumeProgressFormatter` ~156-232, `BrowseLabelFormatter.tileSubtitle` ~252)
- Test: `T/AppUITests/AppUITests.swift` (`testVolumeProgressFormatter` ~3777; beside `testBrowseTerminologyMatchesCrossClientContract` ~6327)

**Interfaces:**
- Consumes: the three contract sections (Task 3).
- Produces: `VolumeProgressFormatter.placeWords(page: Int?, percent: Int?, isBook: Bool, upNext: Bool) -> String?`, `continueCaption(volume: Double?, end: Double?, words: String?) -> String`; `continueReadingCaption(for:)` now returns the volume and place ("Vol. 3 · page 19"); `seriesVolumeSubtitle(for:editions:showProgress:)` gives "page 5" or "42%" (not "p. 5 / 24"), "Completed", or "N pages" when `showProgress` is false; `BrowseLabelFormatter.tileSubtitle(for: Series, showReadCount: Bool) -> String?` adds " · N read" with N = `volumeCount - unreadCount`.

- [ ] **Step 1: Write the failing tests:** `testPlaceWordsMatchCrossClientContract`, `testContinueCaptionsMatchCrossClientContract`, `testSeriesReadCountsMatchCrossClientContract` loading `browse-terminology` with `loadAppUIContract`; update `testVolumeProgressFormatter`'s "p. 5 / 24" expectations to "page 5".
- [ ] **Step 2: Run and watch them fail:** `--filter AppUITests`.
- [ ] **Step 3: Implement** the functions; the comic page is `pageIndex + 1`, the book percent `bookProgressPercentText`'s figure.
- [ ] **Step 4: Run and see them pass.**
- [ ] **Step 5: Commit** "Use the shared place words on iOS".

### Task 8: The server's place on iOS

**Files:**
- Modify: `P/TaiyakuAPI/TaiyakuDTOs.swift` (`TaiyakuWorkCardDTO` ~219), `P/TaiyakuAPI/TaiyakuClient.swift` (`buildVolume` ~1082), `P/CoreModels/Models.swift` (`Volume` ~347), `P/Storage/DatabaseManager.swift` (new `v17_server_place` before `return migrator` ~588, as `v11_read_unread_marks` ~466), `P/Storage/CatalogStore.swift` (`upsertVolumes` ~2116-2140, the SELECT lists ~1321-1857, the row mapper ~2253), `P/AppUI/LibraryView.swift` (`progressFraction`, captions)
- Test: `T/TaiyakuAPITests`, `T/StorageTests`, `T/AppUITests/AppUITests.swift`

**Interfaces:**
- Consumes: the JSON `"place": {"page", "percent"}` (Task 2).
- Produces: `public struct ServerPlace: Codable, Hashable, Sendable { public let page: Int; public let percent: Int }`; `TaiyakuWorkCardDTO.place: ServerPlace?`; `Volume.serverPlace: ServerPlace?` in columns `server_place_page` and `server_place_percent`, written with the same conflict policy as `serverReadState`.

- [ ] **Step 1: Write the failing tests:** `testWorkCardDecodesPlace` (present and absent); `testServerPlaceRoundTrips` through `CatalogStore`; `testServerPlaceFillsAVolumeWithNoLocalProgress` (`serverReadState == .inProgress`, no `progress`: fraction 0.4 and caption "Vol. 3 · page 19"); `testLocalProgressBeatsServerPlace`.
- [ ] **Step 2: Run and watch them fail.**
- [ ] **Step 3: Implement;** the formatter uses `serverPlace` only when `progress` is nil and `serverReadState == .inProgress`.
- [ ] **Step 4: Run and see them pass,** then the whole package.
- [ ] **Step 5: Commit** "Show the server's place for volumes read elsewhere on iOS".

### Task 9: The line, the settings and the marks on iOS

**Files:**
- Create: `P/AppUI/ReadLine.swift`
- Modify: `P/CoreModels/ReaderPreferences.swift` (~25), `P/AppUI/SettingsView.swift` (beside the multi-edition picker ~124), `P/AppUI/LibraryView.swift` (Continue gate ~654, `ContinueReadingCard` bar ~1272-1288 and caption ~1306, `SeriesGridTile` capsule ~1390-1408 and subtitle ~1377), `P/AppUI/SeriesDetailView.swift` (`volumeProgressBar` ~644, checkmarks ~531 and ~626, subtitles ~548 and ~597), `clients/ios/README.md:21`, `docs/guide/reading.md` (iOS part ~176)
- Test: `T/CoreModelsTests` (preferences), `T/AppUITests/AppUITests.swift`, and a simulator-only test beside `AuthenticatedCoverImageTests`

**Interfaces:**
- Consumes: Tasks 7 and 8.
- Produces: `public enum ContinueStripMode: String, Sendable, Hashable, Codable, CaseIterable { case off, covers, progress }`; `ReaderPreferences.continueStrip: ContinueStripMode = .progress` and `readingProgress: Bool = true`, both decoded with `decodeIfPresent ?? default`; `struct ReadLine: View { let fraction: Double; let spoken: Bool }` with accessibility identifier `read-line`; spoken, it is labelled "N% read" (grid and series detail), otherwise hidden from VoiceOver (Continue, whose caption says it).

- [ ] **Step 1: Write the failing tests:** `testOldPreferencesDecodeWithProgressDefaults` (stored JSON without the keys); `ContinueReadLineLayoutTests.continueLinesShareOneHeight` (simulator): an `HStack` of two `ContinueReadingCard`s with 2:3 and 3:2 images hosted in a window; both `read-line` frames have the same `maxY`, equal to their cover's.
- [ ] **Step 2: Run and watch them fail:** `--filter CoreModelsTests`; the simulator test with `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -only-testing:AppUITests/ContinueReadLineLayoutTests` (clients/ios/README.md).
- [ ] **Step 3: Implement.** `ReadLine` replaces both 3.5 pt bars and is added to a standalone book's `SeriesGridTile`; Continue is hidden under `.off` and draws no line or place words under `.covers`; with `readingProgress` off the grid and series detail draw no line, no checkmark and no "N read", and subtitles give the page count; the unread capsule goes and the offline arrow stays. A "Library" section in Settings holds a "Continue" picker (Off, Covers, Progress) and a "Reading progress" toggle. Rewrite the README's line 21 and add the two settings to the guide's iOS part.
- [ ] **Step 4: Run the package tests and the simulator test,** then build the app for the simulator (clients/ios/README.md), and `scripts/check-all.sh` with its last line quoted.
- [ ] **Step 5: Commit** "Draw reading progress on iOS covers, with its settings".
