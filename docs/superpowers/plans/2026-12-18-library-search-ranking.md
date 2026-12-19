# Library Search Ranking Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Rank library search matches deterministically by match quality, field priority, and natural numeric title order across the Rust server, Web UI, and iOS client while keeping the matched item set unchanged.

**Architecture:** Both the Rust server (`taiyaku-library`) and iOS local search (`TaiyakuKit`) run the same 10-tier match ladder (canonical exact/prefix/word-boundary/substring ahead of separator-collapsed matches), field priority (`primary title > series alias > volume title > author`), and `digit_run_cmp` title tie-breaker, verified by a new shared JSON contract (`docs/contracts/library-search-ranking.json`). `GET /api/library/search` keeps `searchVersion: 2`, returns `series` and `unfiled` in ranked order, and adds an additive interleaved `order` list that both Web and iOS honor.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `taiyaku-read`, SQLite/rusqlite), TypeScript/React (`web/`, Vitest), Swift 6 (`clients/ios/Packages/TaiyakuKit`, Swift Testing).

**Spec:** `docs/superpowers/specs/2026-12-18-library-search-ranking-design.md`

## Global Constraints

- Keep all 32 vectors in `docs/contracts/library-search.json` passing with identical boolean `matches` results.
- Keep `searchVersion: 2` on `GET /api/library/search`; `order` is additive and optional on the wire, and omitted from `GET /api/library/series`.
- Preserve `browse::search`'s O(1) SQL statement count (no per-hit queries).
- Visibility and library-grant scoping must prevent hidden works, hidden editions, or out-of-scope authors from affecting a visible item's rank.
- Handle punctuation-only queries (`ignores_separators == false`, e.g. `-`, `%`) without empty-token panics.
- Preserve Web's "Show together" (interleaved) and "Keep apart" (Series and Books sections, each ranked) views, and iOS's multi-source `Presentation.sourceRows` grouping (each source row ranked).
- Use "directory", never "folder", in docs, UI text, and new code; keep history markers out of added code comments (`scripts/check-comments.mjs`).

## Review Focus

1. **Multi-occurrence whole-word promotion:** In `"My Oshiete Oshi"` for query `"oshi"`, the earlier `" oshi"` is word-start (`Oshiete`) and the later `" oshi"` is whole-word (`Oshi`); both Rust and Swift must score Tier 3, not Tier 4. Covered by Task 1 & Task 2 & Task 4 contract vectors.
2. **Best-match retention across multiple rows for the same item:** When a series matches weakly on an earlier row (e.g. compact mid-word in an alias or volume) and strongly on a later row (primary title), `collect_hits` and iOS local ranking must keep the minimum `(tier, field)` rather than stopping on first match. Covered by Task 2 & Task 4 unit tests.
3. **Out-of-scope metadata cannot boost rank:** A visible series whose hidden edition/member in an ungranted library holds an exact-match title or author must keep only the rank from its visible rows. Covered by Task 2 Rust scoping test.
4. **Un-upgraded `searchVersion: 2` server without `order` on iOS:** A new iOS client talking to an older v2 server that omits `order` must treat `remote.ids` as authoritative membership without un-ranking locally matched hits back to alphabetical order. Covered by Task 4 `LibrarySearchTests`.
5. **Malformed or partial `order` payloads on Web & iOS:** Duplicate refs, unknown IDs/slugs, or items omitted from `order` must never duplicate tiles, crash, or drop matched hits. Covered by Task 1 wire vectors, Task 3 Web tests, and Task 4 iOS tests.

---

## File Map

- Create: `docs/contracts/library-search-ranking.json` — shared ranking tier, field-priority, tie-break, and wire-order contract vectors.
- Modify: `docs/contracts/README.md` — register `library-search-ranking.json`.
- Modify: `crates/taiyaku-library/src/browse.rs` — add `SearchHitRef`, add `order: Vec<SearchHitRef>` to `SearchResults`.
- Modify: `crates/taiyaku-library/src/browse/search.rs` — implement tiered ranking, field priority, best-match aggregation, and interleaved `order`.
- Modify: `crates/taiyaku-library/src/browse/tests.rs` — contract tests, ranking/field/scope/tie-break unit tests.
- Modify: `crates/taiyaku-serve/src/library_api.rs` — serialize `order` on `GET /api/library/search`.
- Modify: `crates/taiyaku-serve/src/library_api/tests.rs` — HTTP tests for ranked `series`, `unfiled`, and interleaved `order`.
- Modify: `web/src/library.ts` — add `SearchHitRef`, optional `order` on `SearchHits`, and `searchTilesOf(hits)`.
- Modify: `web/src/Library.tsx` — render `searchTilesOf(hits)` instead of `sortedTiles(tilesOf(hits), 'title')`.
- Modify: `web/tests/contracts.test.ts`, `web/tests/library.test.ts`, `web/tests/Library.test.tsx` — wire-order contract, unit, and UI tests.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift` — add `TaiyakuSearchHitRefDTO` and optional `order` on `TaiyakuLibraryGridDTO`.
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibrarySearch.swift` — add shared tier ranker, `digitRunSortKey`, `hasServerOrder`, and ranked `items(...)`.
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`, `Tests/AppUITests/AppUITests.swift`, `Tests/AppUITests/LibrarySearchTests.swift` — DTO decoding, shared contract, and reconciliation tests.
- Modify: `docs/guide/reading.md`, `clients/ios/README.md`, `docs/status.md` — document search ranking and update test counts.

---

### Task 1: Shared ranking contract

**Files:**
- Create: `docs/contracts/library-search-ranking.json`
- Modify: `docs/contracts/README.md`

**Interfaces:**
- Produces: `docs/contracts/library-search-ranking.json` with top-level schema:
  ```json
  {
    "ranking": [
      {
        "name": "string",
        "query": "string",
        "requiresAliases": false,
        "candidates": [
          {
            "id": "string",
            "title": "string",
            "kind": "series" | "unfiled",
            "aliases": ["string"],
            "volumes": ["string"],
            "authors": ["string"]
          }
        ],
        "expectedOrder": ["string"]
      }
    ],
    "wireOrder": [
      {
        "name": "string",
        "series": [{ "id": 1, "title": "string" }],
        "unfiled": [{ "id": 10, "slug": "string", "title": "string" }],
        "order": [{ "kind": "series", "id": 1 }, { "kind": "unfiled", "slug": "string" }],
        "expected": ["series:1", "unfiled:string"]
      }
    ]
  }
  ```
  (`aliases`, `volumes`, `authors`, `kind` default to empty/`"series"` when omitted; `order` is omitted/null in missing-order fallback vectors.)

- [ ] **Step 1: Author `docs/contracts/library-search-ranking.json`**

Include vectors covering every requirement from Spec §5, §6, §7, and Review Focus:
1. `oshi-full-tier-ladder`: query `"oshi"` across all 10 tiers (`"Oshi"`, `"[Oshi no Ko]"`, `"Oshiete"`, `"My Oshi"`, `"My Oshiete"`, `"Hoshi"`, `"O - Shi"`, `"O - Shiori"`, `"Foo O - Shi"`, `"Kino - Shiori"`).
2. `oshi-multi-occurrence-whole-word`: query `"oshi"` with `"My Oshiete Oshi"` (Tier 3) beating `"My Oshiete"` (Tier 4).
3. `oshinoko-compact-tiers`: query `"oshinoko"` with `"Oshinoko"` (0), `"Oshinoko Anthology"` (1), `"[Oshi no Ko]"` (6), `"[Oshi no Ko] Vol. 1"` (7), `"The [Oshi no Ko] Guide"` (8), `"Hoshi no Ko"` (9).
4. `cjk-hanayome-tiers`: query `"花嫁"` with `"花嫁"` (0), `"花嫁の物語"` (2), `"五等分の花嫁"` (5), `"花・嫁"` (6), `"五等分の花・嫁"` (9).
5. `multilingual-korean-and-latin`: query `"별빛도서관"` with `"별빛도서관"` (0) before `"별빛 도서관"` (6); and separate case query `"cafe"` with `"Café"` (0) before `"Ｃａｆé de Paris"` (1) before `"A Café"` (3) before `"Decafe"` (5) before `"Ca - Fe"` (6).
6. `punctuation-only-dash`: query `"-"` with `"-"` (0), `"-Title"` (2), `"One-Two"` (5).
7. `punctuation-only-percent`: query `"%"` with `"%"` (0), `"%100"` (2), `"100% Real"` (5).
8. `field-priority-with-aliases` (`requiresAliases: true`): query `"oshi"` where all 4 candidates tie at Tier 1 (whole-word prefix): primary title `"Oshi no Ko"` > series alias `"Oshi Guide"` on `"【推しの子】"` > volume title `"Oshi Special"` on `"Anthology"` > author `"Oshi Tanaka"` on `"Unrelated"`.
9. `field-priority-without-aliases` (`requiresAliases: false`): same tie at Tier 1 across primary title > volume title > author (so iOS runs it verbatim).
10. `tier-beats-field-priority` (`requiresAliases: true`): query `"oshi"` where alias exact `"Oshi"` > author whole-word prefix `"Oshi Tanaka"` > volume literal substring `"Hoshi"` > primary title compact mid-word `"Kino - Shiori"`.
11. `tier-beats-field-priority-local` (`requiresAliases: false`): query `"oshi"` where author whole-word prefix `"Oshi Tanaka"` > volume literal substring `"Hoshi"` > primary title compact mid-word `"Kino - Shiori"`.
12. `numeric-title-tiebreak-and-kind`: query `"Vol"` with equal-tier candidates `"Vol 1.10"` (series), `"Vol 1.5"` (unfiled), `"Vol 1.5"` (series), `"Vol 2"` (series) → expected `["vol-1-5-series", "vol-1-5-unfiled", "vol-1-10-series", "vol-2-series"]`.
13. `wireOrder` cases:
    - `interleaved-series-and-unfiled`: `order` interleaves unfiled before series before unfiled.
    - `missing-order-fallback`: `order` omitted → series array order followed by unfiled array order.
    - `defensive-duplicates-unknowns-and-leftovers`: `order` contains a duplicate ref, an unknown series ID, an unknown slug, and omits one series and one unfiled item → deduplicated valid refs in `order` sequence followed by omitted series then omitted unfiled items.

- [ ] **Step 2: Register `library-search-ranking.json` in `docs/contracts/README.md`**

Add a row to the Contracts table documenting what `library-search-ranking.json` governs and which Rust, Web, and iOS suites enforce it.

- [ ] **Step 3: Validate JSON syntax**

Run: `python3 -m json.tool docs/contracts/library-search-ranking.json > /dev/null`
Expected: exit 0.

- [ ] **Step 4: Commit**

```bash
git add docs/contracts/library-search-ranking.json docs/contracts/README.md
git commit -m "Add library search ranking cross-client contract"
```

---

### Task 2: Server search ranking and interleaved `order` (`taiyaku-library` + `taiyaku-serve`)

**Files:**
- Modify: `crates/taiyaku-library/src/browse.rs` (around `SearchResults`, lines 305-320)
- Modify: `crates/taiyaku-library/src/browse/search.rs` (lines 1-183)
- Modify: `crates/taiyaku-library/src/browse/tests.rs` (around lines 700-865)
- Modify: `crates/taiyaku-serve/src/library_api.rs` (around lines 755-795)
- Modify: `crates/taiyaku-serve/src/library_api/tests.rs`

**Interfaces:**
- Consumes: `docs/contracts/library-search-ranking.json`, `docs/contracts/library-search.json`, `taiyaku_read::digit_run_cmp`.
- Produces:
  - `taiyaku_library::browse::SearchHitRef`:
    ```rust
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum SearchHitRef {
        Series(i64),
        Unfiled(String),
    }
    ```
  - `taiyaku_library::browse::SearchResults { pub series: Vec<SeriesCard>, pub unfiled: Vec<WorkCard>, pub order: Vec<SearchHitRef> }`
  - `GET /api/library/search` JSON response:
    `{ "query": String, "searchVersion": 2, "series": [...], "unfiled": [...], "order": [{ "kind": "series", "id": i64 } | { "kind": "unfiled", "slug": String }] }`

- [ ] **Step 1: Write failing Rust unit and contract tests in `crates/taiyaku-library/src/browse/tests.rs`**

Add tests:
1. `search_ranks_the_shared_contract_vectors`: loads `../../../../docs/contracts/library-search-ranking.json`, builds an in-memory `Library` per `ranking` vector (creating `series` + `series_title` with `is_primary = 1` for primary and `0` for aliases, or unfiled `work` for `kind == "unfiled"`, plus `work` rows for `volumes`, plus visible `member`/`scan_entry` rows for `authors`), calls `browse::search`, and asserts `hits.order` maps back to `expectedOrder` exactly — and verifies `hits.series` and `hits.unfiled` preserve relative order matching `hits.order`.
2. `search_keeps_best_rank_across_multiple_rows_for_one_series`: creates a series with primary title `"Oshi no Ko"` and alias `"Kino - Shiori"` (and a second series with alias `"Oshi no Ko"` and primary title `"Kino - Shiori"`, plus volumes/authors inserted in reverse quality order) and asserts the best `(tier, field)` wins regardless of row arrival order.
3. `search_rank_ignores_metadata_outside_the_callers_grant`: creates a series spanning two roots (root A visible, root B hidden); root A has volume `"Kino - Shiori"` (weak compact match for `"oshi"`), root B has volume `"Oshi"` and author `"Oshi"`; creates a second visible series `"Hoshi"` (Tier 5 literal substring). Assert a reader granted only root A gets `["Hoshi", <first series>]` (proving hidden root B's exact match did not promote the first series).
4. `search_uses_primary_title_fallback_rule_for_field_priority`: series with no `is_primary = 1` row has two `series_title` rows (`rowid` 1 `"Oshi A"`, `rowid` 2 `"Oshi B"`): `"Oshi A"` gets primary field priority (0) and `"Oshi B"` gets alias priority (1), matching `SERIES_TITLE`.

- [ ] **Step 2: Run the new Rust tests to verify they fail**

Run: `cargo test -p taiyaku-library search_ranks_the_shared_contract_vectors`
Expected: FAIL (missing `hits.order` field / compilation error).

- [ ] **Step 3: Add `SearchHitRef` and `SearchResults.order` in `crates/taiyaku-library/src/browse.rs`**

Add `pub enum SearchHitRef { Series(i64), Unfiled(String) }` and `pub order: Vec<SearchHitRef>` on `SearchResults`.

- [ ] **Step 4: Implement tiered ranking and interleaved ordering in `crates/taiyaku-library/src/browse/search.rs`**

Implement cleanly:
- `#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)] struct MatchRank { tier: u8, field: u8 }`
- `struct PreparedQuery { literal: String, canonical: String, compact: String, ignores_separators: bool }`
- `fn score_text(query: &PreparedQuery, raw: &str) -> Option<u8>` implementing Spec §5.1–§5.2 exactly:
  - When `!query.ignores_separators`: check `literal` (`==` → 0, `starts_with` → 2, `contains` → 5).
  - When `query.ignores_separators`: normalize `raw`, extract non-empty `!ignored(ch)` tokens, build `compact` and `canonical` (single ASCII space between tokens); return `None` if `!compact.contains(&query.compact)`; check Tiers 0..=9 in order, scanning **all** occurrences of `" " + query.canonical` in `canonical` for Tier 3 whole-word before falling back to Tier 4 word-start, and checking cumulative UTF-8 byte offsets of `tokens` in `compact` for Tier 8.
- Update `collect_hits` to return `HashMap<i64, MatchRank>` for `series` and `unfiled`:
  - Keep a **single SQL statement** using a `primary_series_title` CTE with the exact `SERIES_TITLE` expression (`COALESCE(MAX(CASE WHEN st.is_primary = 1 THEN st.title END), (SELECT st2.title FROM series_title st2 WHERE st2.series_id = s.id ORDER BY st2.rowid LIMIT 1), s.sort_title)`).
  - Emit a 4th column `field` (`0` for primary series title and unfiled `work.title`, `1` for non-primary `series_title` alias, `2` for filed `work.title`, `3` for `se.author`).
  - Skip scoring a row only if the item already has `MatchRank { tier: 0, field: 0 }` (never skip merely because the ID is in the map).
  - Record `entry.and_modify(|best| *best = (*best).min(rank)).or_insert(rank)`.
- In `search(...)`:
  - After fetching `results.series` and `results.unfiled` via `series_cards` and `unfiled_cards` (which already arrive in natural `digit_run_cmp` + SQL tiebreak order):
  - Stable-sort `results.series` by `hits.series[&card.id]`.
  - Stable-sort `results.unfiled` by `hits.unfiled[&card.id]`.
  - Build `results.order` by merging/sorting all series and unfiled cards with key `(rank, digit_run_cmp(title), is_unfiled, sql_order_index)` (remember `series_cards` and `unfiled_cards` already preserved SQL tiebreak order on equal `digit_run_cmp`; store each card's pre-rank index so equal-title ties stay deterministic and `series` precedes `unfiled` on identical titles).

- [ ] **Step 5: Run `taiyaku-library` search tests (and verify `dotted_titles_sort_by_separate_digit_runs_in_every_search_hit` statement count)**

Run: `cargo test -p taiyaku-library search`
Expected: PASS (all existing and new search tests, including `library-search.json`, `library-search-ranking.json`, and O(1) statement count).

- [ ] **Step 6: Write failing HTTP test in `crates/taiyaku-serve/src/library_api/tests.rs`**

Add `search_returns_ranked_hits_and_interleaved_order`:
- Creates a series `"Kino - Shiori"`, a series `"Oshi no Ko"`, and an unfiled work `"Oshi"` (slug `"oshi"`).
- Requests `GET /api/library/search?q=oshi`.
- Asserts `body["searchVersion"] == 2`, `body["series"]` titles are `["Oshi no Ko", "Kino - Shiori"]`, `body["unfiled"]` titles are `["Oshi"]`, and `body["order"]` is `[{"kind": "unfiled", "slug": <slug>}, {"kind": "series", "id": <oshi_no_ko_id>}, {"kind": "series", "id": <kino_id>}]`.
- Also verifies empty query / zero-match query returns `"order": []`, and `GET /api/library/series` does NOT include an `"order"` key.

- [ ] **Step 7: Run HTTP test to verify it fails, then serialize `order` in `crates/taiyaku-serve/src/library_api.rs`**

Run: `cargo test -p taiyaku-serve search_returns_ranked_hits_and_interleaved_order`
Expected: FAIL (`order` missing).

Update `library_api::search` to emit `"order"` mapping `SearchHitRef::Series(id)` → `{ "kind": "series", "id": id }` and `SearchHitRef::Unfiled(slug)` → `{ "kind": "unfiled", "slug": slug }`.

- [ ] **Step 8: Run `taiyaku-serve` search tests and hand-mutate check**

Run: `cargo test -p taiyaku-serve library_api::tests::`
Expected: PASS.
Hand-mutate check (per `AGENTS.md`): temporarily reverse `order` or short-circuit Tier 3 to Tier 4, confirm the new tests fail, then revert.

- [ ] **Step 9: Commit**

```bash
git add crates/taiyaku-library/src/browse.rs crates/taiyaku-library/src/browse/search.rs crates/taiyaku-library/src/browse/tests.rs crates/taiyaku-serve/src/library_api.rs crates/taiyaku-serve/src/library_api/tests.rs
git commit -m "Rank library search hits and return interleaved order"
```

---

### Task 3: Web search result ordering (`web/`)

**Files:**
- Modify: `web/src/library.ts` (around `SearchHits`, `tilesOf`)
- Modify: `web/src/Library.tsx` (around line 741 `hitTiles`)
- Modify: `web/tests/contracts.test.ts`
- Modify: `web/tests/library.test.ts`
- Modify: `web/tests/Library.test.tsx`

**Interfaces:**
- Consumes: `GET /api/library/search` JSON `{ query, searchVersion, series, unfiled, order? }`, `docs/contracts/library-search-ranking.json` (`wireOrder` section).
- Produces:
  - `export type SearchHitRef = { kind: 'series'; id: number } | { kind: 'unfiled'; slug: string }` in `web/src/library.ts`
  - `export interface SearchHits extends Grid { query: string; order?: readonly SearchHitRef[] }`
  - `export function searchTilesOf(hits: SearchHits): Tile[]`

- [ ] **Step 1: Write failing Web contract, unit, and UI tests**

1. In `web/tests/contracts.test.ts`: load `library-search-ranking.json` (`wireOrder`), run `searchTilesOf` on each vector (building minimal `SeriesCard`/`WorkCard` stubs from the vector's `series`/`unfiled`), and assert each returned tile maps to `expected` (`series:<id>` / `unfiled:<slug>`).
2. In `web/tests/library.test.ts`: test `searchTilesOf` directly with interleaved `order`, missing `order` (preserves server order without alphabetical re-sorting), duplicate refs, unknown refs, and omitted leftovers.
3. In `web/tests/Library.test.tsx`: add tests verifying:
   - Search results render in server `order` (e.g., unfiled `"Zeta Exact"` before series `"Alpha Weak"`, NOT alphabetically sorted by title).
   - When `seriesAndBooks` preference is `'apart'`, Series and Books sections each preserve their ranked order from `hits.order`.

- [ ] **Step 2: Run Web tests to verify they fail**

Run: `pnpm --dir web exec vitest run --project node tests/contracts.test.ts tests/library.test.ts && pnpm --dir web exec vitest run --project jsdom tests/Library.test.tsx -t "order"`
Expected: FAIL (`searchTilesOf` not exported / results sorted alphabetically).

- [ ] **Step 3: Implement `SearchHitRef`, `SearchHits.order`, and `searchTilesOf` in `web/src/library.ts` and wire into `web/src/Library.tsx`**

- In `web/src/library.ts`:
  - Define `SearchHitRef` and add optional `order?: readonly SearchHitRef[]` on `SearchHits`.
  - Implement `searchTilesOf(hits: SearchHits): Tile[]`:
    - If `hits.order === undefined`, return `tilesOf(hits)`.
    - Index `hits.series` by `id` and `hits.unfiled` by `slug`, track seen keys, walk `hits.order` pushing matching tiles once each, then append any unseen `hits.series` followed by any unseen `hits.unfiled`.
- In `web/src/Library.tsx`:
  - Import `searchTilesOf` from `./library`.
  - Change `hitTiles` from `sortedTiles(tilesOf(hits), 'title')` to `searchTilesOf(hits)`.
  - Update the comment above `visible`/`hitTiles` (keep it free of history markers).

- [ ] **Step 4: Run Web unit, jsdom, lint, and typecheck**

Run: `pnpm --dir web exec vitest run --project node tests/contracts.test.ts tests/library.test.ts && pnpm --dir web exec vitest run --project jsdom tests/Library.test.tsx && pnpm --dir web lint && pnpm --dir web typecheck`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add web/src/library.ts web/src/Library.tsx web/tests/contracts.test.ts web/tests/library.test.ts web/tests/Library.test.tsx
git commit -m "Preserve server search ranking in web library results"
```

---

### Task 4: iOS shared ranking, `digit_run_cmp`, and wire-order reconciliation (`TaiyakuKit`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift` (around `TaiyakuLibraryGridDTO`, lines 28-40)
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibrarySearch.swift` (lines 1-414)
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift` (around line 6136)
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LibrarySearchTests.swift`

**Interfaces:**
- Consumes: `docs/contracts/library-search-ranking.json`, `docs/contracts/library-search.json`, `GET /api/library/search` wire payload.
- Produces:
  - `public enum TaiyakuSearchHitRefDTO: Codable, Sendable, Equatable { case series(id: Int); case unfiled(slug: String) }`
  - `TaiyakuLibraryGridDTO.order: [TaiyakuSearchHitRefDTO]?` (default `nil` in `init` so existing call sites stay valid)
  - `LibrarySearchLookup.MatchRank: Comparable, Sendable` (`tier: Int`, `field: Int`)
  - `LibrarySearchLookup.RemoteMatches` with `orderedIDs: [String]`, `ids: Set<String>`, `rankIndex: [String: Int]`, `isComplete: Bool`, `hasServerOrder: Bool`
  - `LibrarySearchLookup.localMatchRanks(query: String) -> [String: MatchRank]` (keep `localMatches(query:) -> Set<String>` as a thin wrapper `Set(localMatchRanks(query:).keys)` if existing tests call it)

- [ ] **Step 1: Write failing Swift tests**

1. In `TaiyakuAPITests.swift`:
   - Decode `TaiyakuLibraryGridDTO` with `"order": [{"kind": "unfiled", "slug": "oshi"}, {"kind": "series", "id": 7}]`, verify `order` decodes and round-trips, and verify decoding without `"order"` yields `order == nil`.
   - Also verify unknown `"kind"` values in `order` are skipped safely rather than failing the whole response decode (or ignored gracefully).
2. In `AppUITests.swift`:
   - Add `testCachedLibrarySearchRankingMatchesCrossClientContract`: loads `docs/contracts/library-search-ranking.json`.
   - For each `ranking` vector with `requiresAliases != true`: inserts candidates into in-memory `CatalogStore` (setting `itemKind: .book` for `kind == "unfiled"`, inserting `volumes` and `authors`, with deliberate reverse `updatedAt` timestamps so `CatalogStore.fetchSeries` order cannot accidentally pass!), runs `LibrarySearch` offline (`fetch` returns `nil`), and asserts `presentation.items.map(\.id) == expectedOrder`.
   - For each `wireOrder` vector: builds `TaiyakuLibraryGridDTO` from the vector and asserts `Target.matches(in: grid)` equals `expected` (mapped through `TaiyakuClient.seriesID` / `TaiyakuClient.unfiledSeriesID`).
3. In `LibrarySearchTests.swift`:
   - `upgradedServerOrderIsAuthoritativeAndInterleavesSeriesAndBooks`: server returns `searchVersion: 2` with `order` putting an unfiled book before a series (opposite of local browse order); assert `result.items` follows server `order`.
   - `unupgradedV2ServerWithoutOrderKeepsAuthoritativeMembershipAndLocalRank`: server returns `searchVersion: 2` with `order: nil`, alphabetical `series: [Kino - Shiori, Oshi no Ko, AliasOnly]`; assert `result.items` puts locally ranked `Oshi no Ko` before `Kino - Shiori` and keeps remote-only `AliasOnly` after locally ranked hits, while dropping any out-of-scope cached item not in `remote.ids`.
   - `localMatchKeepsBestRankAcrossSeriesAndVolumes`: a series with a weak title match and a strong volume title match ranks by its strong volume match, not its weak title match.
   - `allLibrariesMultiSourcePreservesRankedOrderWithinEachSourceRow`: two sources (`Server` and `On Device`), each with weak and strong hits; assert `sourceRows` preserves ranked order inside each source's row.

- [ ] **Step 2: Run Swift tests to verify they fail**

Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "LibrarySearch|TaiyakuAPI"`
Expected: FAIL (missing `order` / `TaiyakuSearchHitRefDTO` / unranked order).

- [ ] **Step 3: Implement `TaiyakuSearchHitRefDTO` and `TaiyakuLibraryGridDTO.order` in `TaiyakuDTOs.swift`**

- Add `TaiyakuSearchHitRefDTO` with custom `Codable` encoding/decoding `{ "kind": "series", "id": Int }` and `{ "kind": "unfiled", "slug": String }`.
- Decode `order` resiliently in `TaiyakuLibraryGridDTO` (if an entry has an unknown future `kind`, skip it rather than failing the whole grid decode).

- [ ] **Step 4: Implement shared ranking, `digitRunSortKey`, and reconciliation in `LibrarySearch.swift`**

- Extend `LibrarySearchText` to also compute `tokens: [String]`, `canonical: String`, and `compact: String` using the exact same separator/whitespace predicate already in `LibrarySearchText`.
- Add `MatchRank(tier: Int, field: Int)` (`Comparable`) and `score(query:against:)` implementing Spec §5.1–§5.2 (same 10 tiers, multi-occurrence Tier 3 scan, token-boundary Tier 8 check, punctuation-only query tiers 0/2/5).
- Add `digitRunSortKey(_ title: String) -> [UInt8]` mirroring `ArchivePageRules.sortKey` **without** the decimal `.` joining branch, matching `taiyaku_read::digit_run_cmp` byte-for-byte.
- Update `Target.matches(in grid:)` to follow `grid.order` when non-nil (deduplicating, ignoring unknown refs, appending any unreferenced items from `grid.series`/`grid.unfiled` defensively), falling back to `grid.series` + `grid.unfiled` when `grid.order == nil`.
- Update `RemoteMatches` to store `orderedIDs: [String]`, `ids: Set<String>`, `rankIndex: [String: Int]`, `isComplete: (grid.searchVersion ?? 0) >= 2`, and `hasServerOrder: grid.order != nil`.
- Update `localMatchRanks(query:)` to score `series` (`field: 0` for `title`, `field: 3` for `author`) and `volumes` (`field: 2` for `title`, `field: 3` for `author`), keeping the minimum `MatchRank` per `seriesID`.
- Update `items(localRanks:remoteMatches:)` per Spec §6.3:
  - Membership per source: `remote?.isComplete == true` → `remote.ids`; else `(remote?.ids ?? []) ∪ localRanks.keys`.
  - Ordering per source: if `remote?.isComplete == true && remote?.hasServerOrder == true` → sort by `(remote.rankIndex[id] ?? .max, catalogIndex)`; else sort locally ranked items first by `(localRank, digitRunSortKey(title), itemKind == .book, catalogIndex)` followed by remote-only items by `(remote?.rankIndex[id] ?? .max, catalogIndex)`.
  - Preserve `sources` grouping compatibility for `Presentation.sourceRows`.

- [ ] **Step 5: Run the full SwiftPM test suite and hand-mutate check**

Run: `TAIYAKU_SKIP_LOOPBACK_TESTS=1 swift test --package-path clients/ios/Packages/TaiyakuKit`
Expected: PASS (all SwiftPM tests green).
Hand-mutate check: temporarily disable Tier 3 multi-occurrence scan or `hasServerOrder` check, confirm the new tests fail, then revert.

- [ ] **Step 6: Commit**

```bash
git add clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibrarySearch.swift clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AppUITests.swift clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LibrarySearchTests.swift
git commit -m "Add ranked library search and wire-order support on iOS"
```

---

### Task 5: Documentation and full gate verification

**Files:**
- Modify: `docs/guide/reading.md` (around lines 81-91)
- Modify: `clients/ios/README.md` (around lines 7-17)
- Modify: `docs/status.md` (test counts and `taiyaku-library` search description)

**Interfaces:**
- Consumes: all changes from Tasks 1–4.

- [ ] **Step 1: Update user docs and `docs/status.md`**

1. In `docs/guide/reading.md`: add one sentence in the search paragraph noting that results are ranked by match quality (exact, prefix, and word-boundary matches ahead of mid-word and separator-ignoring matches, with titles ahead of aliases, volume titles, and authors).
2. In `clients/ios/README.md`: note that both online and cached/offline search rank matches by quality using the same rules as the web library.
3. In `docs/status.md`: update the `taiyaku-library` search line to mention tiered relevance ranking (`docs/contracts/library-search-ranking.json`) and update the Rust and web test counts to match the actual test runs.

- [ ] **Step 2: Run the full local gate and SwiftPM tests**

Run:
1. `scripts/check-all.sh` (write full output to a scratch log under `${XDG_STATE_HOME:-$HOME/.local/state}/agents/taiyaku/library-search-ranking/scratch/` and check the exit code and final `all green` line — never pipe `check-all.sh` through `tail`).
2. `TAIYAKU_SKIP_LOOPBACK_TESTS=1 swift test --package-path clients/ios/Packages/TaiyakuKit`
3. Verify `scripts/status-test-count.mjs` passes.

Expected: `scripts/check-all.sh` exits 0 with `all green` (or quotes exact `NOT MEASURED` list), SwiftPM tests exit 0.

- [ ] **Step 3: Commit docs and spec/plan**

```bash
git add docs/guide/reading.md clients/ios/README.md docs/status.md docs/superpowers/specs/2026-12-18-library-search-ranking-design.md docs/superpowers/plans/2026-12-18-library-search-ranking.md
git commit -m "Document library search ranking and update test counts"
```
