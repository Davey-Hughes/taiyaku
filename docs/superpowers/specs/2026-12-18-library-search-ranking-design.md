# Library Search Ranking Design

Date: 2026-12-18

## 1. Intent and Why

Library search currently strips all whitespace and title separators (`TITLE_SEPARATORS`) from both query and candidate text before running a substring check, and returns every match in alphabetical/browse order:

- Server (`crates/taiyaku-library/src/browse/search.rs`) collects matching IDs in `HashSet`s and passes them to `series_cards` / `unfiled_cards`, which sort by natural title order (`digit_run_cmp`).
- Web (`web/src/Library.tsx`) re-sorts search tiles alphabetically with `sortedTiles(tilesOf(hits), 'title')`.
- iOS (`clients/ios/Packages/TaiyakuKit/Sources/AppUI/LibrarySearch.swift`) filters its cached `series` array in catalog browse order, ignoring match quality and server response order.

Relaxed separator-ignoring matching is useful — queries like `oshinoko` find `[Oshi no Ko]` — but it also lets a query like `oshi` match `...o - shi...` (such as `Kino - Shiori`). Without ranking, those weak separator-bridged matches appear ahead of or mixed in with exact and prefix title matches on both web and iOS.

The goal is to keep the current set of matches unchanged and rank results deterministically by match quality across server, web, and iOS.

## 2. Goals, Non-goals, and Anti-goals

### Goals

- Rank library search hits deterministically by match quality, then field priority, then natural title order.
- Use the same ranking rules in the Rust server (`taiyaku-library`) and iOS local search (`TaiyakuKit`), enforced by a shared JSON contract in `docs/contracts/`.
- Interleave series and standalone books (unfiled works) in true relevance order on server, web, and iOS while preserving Web's "Keep apart" view option (Series and Books each remain in ranked order).
- Keep `GET /api/library/search` backward-compatible for already-deployed clients.

### Non-goals

- Tightening or changing which items match a query (no dropping `...o - shi...`, no fuzzy/typo matching, no stemming).
- Changing in-book EPUB text search (`web/src/bookSearch.ts`, `EPUBSearchEngine.swift`).
- Adding search sort controls or match-explanation badges to the UI.
- Re-introducing SQLite FTS5 ranking (`series_fts` and `work_fts` stay untouched).

### Anti-goals

- Breaking deployed iOS builds that check `grid.searchVersion == 2` to decide whether server hits are authoritative.
- Letting iOS search results jump order when the server reply replaces local matches whose winning field is already cached locally.
- Letting a weak separator-collapsed match on a primary title outrank a strong literal match on a series alias, volume title, or author.
- Breaking natural numeric order (`Vol 1.5` before `Vol 1.10`) among equal-rank hits.

## 3. Constraints

- Every vector in `docs/contracts/library-search.json` must continue to pass with the exact same `matches` result.
- Visibility and library-grant scoping must stay airtight: a hidden edition's author or hidden work's title must never affect a visible item's rank.
- Punctuation-only queries (where no alphanumeric character is present, such as `-` or `%`) must rank safely without empty-token panics.
- Multi-source "All Libraries" search on iOS keeps sources grouped by source row (`Presentation.sourceRows`), with each source's items ordered by rank.
- `GET /api/library/search` keeps `searchVersion: 2`; the interleaved `order` field is additive and optional for consumers.

## 4. Approaches Considered

1. **A — Deterministic match tiers shared by server and iOS (Chosen)**
   Score every searchable text into a fixed ladder of match tiers (canonical exact/prefix/word-boundary/substring before separator-collapsed matches), break ties by field priority (primary title > series alias > volume title > author) and natural title order, send ranked `series`, ranked `unfiled`, and an additive interleaved `order` array from `/api/library/search`, and run the same tier function in Swift for local/offline/OPDS sources and pre-response results.
   - *Trade-offs:* Simple to predict, zero floating-point drift between Rust and Swift, no order jump on iOS, preserves numeric title order within equal tiers. Equal-tier titles sort alphabetically rather than shorter-first.
2. **B — Weighted numeric score**
   Compute a continuous score from match type, query-to-title length ratio, match offset, and field weights.
   - *Trade-offs:* Could favor shorter subtitles within a tier, but tuned weights are harder to keep identical in Rust and Swift and can scramble natural numeric volume ordering or let short author names outrank longer titles.
3. **C — Server-only ranking**
   Rank only on the Rust server, leaving iOS local/offline/OPDS search in catalog browse order.
   - *Trade-offs:* Smaller Swift diff, but iOS results visibly reshuffle when the server reply arrives, and offline/On Device/OPDS searches keep bad ordering.

Approach **A** was chosen because cross-client consistency, predictable ordering, and smooth iOS local-to-remote reconciliation matter more than fine-grained length-ratio weighting.

## 5. Ranking Specification

### 5.1 Normalization and Text Forms

Normalization is unchanged from existing library search:

- `literal(s)`: NFKC, Unicode default case folding (`caseless` in Rust; case-insensitive folding in Swift), and combining-mark stripping on Latin base characters only (preserving kana voicing marks and marks on non-Latin scripts).
- `ignored(ch)`: `ch` is Unicode whitespace or appears in `TITLE_SEPARATORS` (`-_‐‑‒–—―·・.,:;!?'"‘’“”()[]{}【】「」『』、。…`).
- `ignores_separators(q)`: `true` when `literal(q)` contains at least one alphanumeric character (Rust `char::is_alphanumeric()`; Swift `scalar.properties.isAlphabetic || scalar.properties.numericType != nil`).

When `ignores_separators(q)` is `true`, split `literal(s)` into contiguous runs of `!ignored(ch)` (discarding empty runs) to produce `tokens(s)`:

- `canonical(s)` = `tokens(s)` joined by a single ASCII space (`" "`). Leading/trailing separators and punctuation are dropped; internal separator runs collapse to one space.
- `compact(s)` = `tokens(s)` concatenated with no separator (identical to removing all `ignored(ch)` characters from `literal(s)`).

Examples:

- `"[Oshi no Ko]"` → `tokens = ["oshi", "no", "ko"]`, `canonical = "oshi no ko"`, `compact = "oshinoko"`
- `"Oshi-no-Ko"` → `canonical = "oshi no ko"`, `compact = "oshinoko"`
- `"Kino - Shiori"` → `canonical = "kino shiori"`, `compact = "kinoshiori"`
- `"【推しの子】"` → `canonical = "推しの子"`, `compact = "推しの子"`
- `"C++ Primer"` → `canonical = "c++ primer"`, `compact = "c++primer"` (`+` is not in `TITLE_SEPARATORS`)

### 5.2 Match Tiers

Lower tier number ranks higher.

#### Normal queries (`ignores_separators(q) == true`)

Let `q_canon = canonical(q)`, `q_compact = compact(q)`, `t_canon = canonical(text)`, `t_compact = compact(text)`.

If `q_compact` is empty or `t_compact` does not contain `q_compact`, the text does not match (`None`).

Otherwise assign the **lowest** matching tier:

| Tier | Name | Condition | Example (`query` → `text`) |
| --- | --- | --- | --- |
| 0 | Exact canonical | `t_canon == q_canon` | `oshi no ko` → `[Oshi no Ko]`, `Oshi-no-Ko` |
| 1 | Whole-word canonical prefix | `t_canon` starts with `q_canon` followed immediately by `' '` | `oshi` → `[Oshi no Ko]` |
| 2 | Canonical prefix | `t_canon` starts with `q_canon` | `oshi` → `Oshiete`, `推し` → `推しの子` |
| 3 | Whole-word canonical match | Some occurrence of `" " + q_canon` in `t_canon` ends `t_canon` or is followed immediately by `' '` | `oshi` → `My Oshi`, `My Oshiete Oshi` |
| 4 | Word-start canonical match | `t_canon` contains `" " + q_canon` | `oshi` → `My Oshiete` |
| 5 | Literal canonical substring | `t_canon` contains `q_canon` | `oshi` → `Hoshi`, `花嫁` → `五等分の花嫁` |
| 6 | Exact compact | `t_compact == q_compact` | `oshinoko` → `[Oshi no Ko]`, `  Oshi   no Ko  ` → `Oshinoko`, `oshi` → `O - Shi` |
| 7 | Compact prefix | `t_compact` starts with `q_compact` | `oshinoko` → `[Oshi no Ko] Vol. 1` |
| 8 | Compact word-boundary | For some token start offset `pos > 0` in `t_compact` (cumulative length of preceding `tokens`), `t_compact[pos..]` starts with `q_compact` | `longroad` → `The Long—Road`, `oshi` → `Foo O - Shi` |
| 9 | Compact mid-word | `t_compact` contains `q_compact` (fallback) | `oshi` → `Kino - Shiori`, `...o - shi...`, `oshinoko` → `Hoshi no Ko` |

Important boundary details:

- **Scan all occurrences for Tier 3:** In `"My Oshiete Oshi"` for query `"oshi"`, the first `" oshi"` is followed by `'e'` (word-start) while the second `" oshi"` ends the string (whole-word). The evaluator must check every occurrence so it scores Tier 3, not Tier 4.
- **Token start offsets for Tier 8:** Because `t_compact` is the exact concatenation of `tokens(text)`, token boundaries are simply the cumulative lengths of `tokens(text)` in the language's native string index unit (UTF-8 bytes in Rust, `String.Index` / UTF-8 offset in Swift). No index map back to the original string is needed.

#### Punctuation/symbol-only queries (`ignores_separators(q) == false`)

Let `q_lit = literal(q)`, `t_lit = literal(text)`.

If `q_lit` is empty or `t_lit` does not contain `q_lit`, the text does not match (`None`).

Otherwise map onto the same tier scale:

- Tier `0`: `t_lit == q_lit`
- Tier `2`: `t_lit` starts with `q_lit`
- Tier `5`: `t_lit` contains `q_lit`

### 5.3 Field Priority

Lower field priority ranks higher when match tier is equal:

| Priority | Field | Server (`browse/search.rs`) | iOS local (`LibrarySearch.swift`) |
| --- | --- | --- | --- |
| 0 | Primary title | Series display title (same selection rule as `SERIES_TITLE`: `is_primary = 1`, else lowest `rowid` in `series_title`, else `series.sort_title`), or unfiled work's `work.title` | `Series.title` (series and standalone books) |
| 1 | Series alias | Any `series_title` row for the series that is not its primary display title | Not stored locally (reconciled by server) |
| 2 | Volume title | `work.title` where `work.series_id IS NOT NULL` | `VolumeSearchMetadata.title` |
| 3 | Author | Visible member `scan_entry.author` | `Series.author` and `VolumeSearchMetadata.author` |

### 5.4 Best-Match Aggregation and Tie-Breaking

- Each item (a series or an unfiled work) keeps the **minimum** `(match_tier, field_priority)` across all visible searchable rows belonging to it.
  - Unlike the current `HashSet` collector, `collect_hits` must not skip subsequent rows for an already-seen item unless that item has already achieved the absolute minimum `(0, 0)`.
- Ordering key for two matched items `a` and `b`:
  1. `rank`: `(match_tier, field_priority)` ascending.
  2. Natural title order:
     - Server: `taiyaku_read::digit_run_cmp(&a.title, &b.title)`, then case-insensitive title / SQL order tiebreak, then series before unfiled, then `id` ascending.
     - iOS local *(builder-check call)*: a Swift port of `taiyaku_read::digit_run_cmp` (same ASCII digit-run + lowercase UTF-8 tokenization as `ArchivePageRules.sortKey`, without decimal joining so `Vol 1.5` sorts before `Vol 1.10`), then series before standalone book (`itemKind != .book` before `.book`), then `catalogIndex` ascending. (`CatalogStore.fetchSeries` sorts by `updatedAt DESC` or `series`-before-`unfiled` `sortOrder`, so using `catalogIndex` directly would violate numeric tie-breaking and cause order jumps when the server replies.)

## 6. Wire Protocol and Client Behavior

### 6.1 Server (`taiyaku-library` and `taiyaku-serve`)

`SearchResults` in `crates/taiyaku-library/src/browse.rs` gains an interleaved order vector:

```rust
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SearchHitRef {
    Series(i64),
    Unfiled(String), // work slug
}

pub struct SearchResults {
    pub series: Vec<SeriesCard>,
    pub unfiled: Vec<WorkCard>,
    pub order: Vec<SearchHitRef>,
}
```

- `results.series` is sorted by each series's best rank, preserving `series_cards`'s natural title order on ties.
- `results.unfiled` is sorted by each unfiled work's best rank, preserving `unfiled_cards`'s natural title order on ties.
- `results.order` interleaves every item in `results.series` and `results.unfiled` by `(rank, digit_run_cmp(title), is_unfiled, pre_rank_idx)`, where `pre_rank_idx` is each card's pre-rank SQL tiebreak order from `series_cards`/`unfiled_cards`, staying consistent with `results.series` and `results.unfiled`.

`GET /api/library/search` keeps `searchVersion: 2` and adds `order`:

```json
{
  "query": "oshi",
  "searchVersion": 2,
  "series": [ ... ],
  "unfiled": [ ... ],
  "order": [
    { "kind": "series", "id": 12 },
    { "kind": "unfiled", "slug": "oshi-one-shot" }
  ]
}
```

- `GET /api/library/series` is unaffected and does not emit `order`.
- `order` is `[]` when there are no matches.

### 6.2 Web (`web/src/library.ts` and `web/src/Library.tsx`)

- Extend `SearchHits` with:
  ```ts
  export type SearchHitRef =
    | { kind: 'series'; id: number }
    | { kind: 'unfiled'; slug: string }

  export interface SearchHits extends Grid {
    query: string
    order?: readonly SearchHitRef[]
  }
  ```
- Add `searchTilesOf(hits: SearchHits): Tile[]` in `web/src/library.ts`:
  - When `hits.order` is present, build the tile list following `hits.order`, ignoring duplicate or unknown refs and appending any remaining series/unfiled items not listed in `order` defensively.
  - When `hits.order` is absent (older server or fixture), return `tilesOf(hits)` in array order without re-sorting.
- In `web/src/Library.tsx`, compute `hitTiles` via `searchTilesOf(hits)` instead of `sortedTiles(tilesOf(hits), 'title')`.
- `SeriesGrid` and `gridParts` need no change: "Show together" renders `hitTiles` in exact interleaved ranked order; "Keep apart" partitions `hitTiles` into `Series` and `Books` while preserving the ranked order inside each section.

### 6.3 iOS (`TaiyakuDTOs.swift` and `LibrarySearch.swift`)

- Add `TaiyakuSearchHitRefDTO` (tagged enum decoding `{ "kind": "series", "id": Int }` and `{ "kind": "unfiled", "slug": String }`) and optional `public let order: [TaiyakuSearchHitRefDTO]?` to `TaiyakuLibraryGridDTO`.
- `LibrarySearchLookup.Target.matches(in grid:)` builds ordered `[String]` IDs using `grid.order` when present (mapping `.series(id)` via `TaiyakuClient.seriesID` and `.unfiled(slug)` via `TaiyakuClient.unfiledSeriesID`, ignoring unknown/duplicate refs and appending any leftover `grid.series`/`grid.unfiled` IDs defensively), falling back to `grid.series` then `grid.unfiled` in array order when `grid.order` is `nil`.
- `LibrarySearchLookup.RemoteMatches` stores `orderedIDs: [String]` (preserving payload order) alongside fast membership/position lookup, sets `isComplete: grid.searchVersion == 2` (keeping `nil`, `1`, and unknown future versions like `3` non-authoritative), and tracks `hasServerOrder: grid.order != nil` separately *(builder-check call: existing deployed `searchVersion: 2` servers emit unranked alphabetical `series`/`unfiled` without `order`, so separating membership authority from order authority avoids un-ranking local hits against un-upgraded servers)*.
- `LibrarySearchLookup` computes local ranks using the exact shared tier and field-priority rules across `series` (`PrimaryTitle`, `Author`) and `volumes` (`VolumeTitle`, `Author`), keeping the best `(matchTier, fieldPriority)` per `seriesID`.
- `LibrarySearchLookup.items(localRanks:remoteMatches:)` builds the result list preserving rank within each source:
  - **Membership per source:** if `remote?.isComplete == true`, include cached `series` items whose ID is in `remote.ids`; otherwise include cached items in `(remote?.ids ?? []) ∪ localRanks.keys`.
  - **Ordering per source:**
    - If `remote?.isComplete == true && remote?.hasServerOrder == true` (upgraded server with ranked `order`): sort by `remote.rankIndex[item.id]` (tie-breaking by `catalogIndex`).
    - Otherwise (no remote, un-upgraded `searchVersion: 2` server without `order`, or legacy/incomplete remote): items with a `localRank` come first sorted by `(localRank, digitRunSortKey(title), itemKind == .book, catalogIndex)`, followed by any remote-only items (e.g., server-only alias hits) sorted by `remote.rankIndex[item.id]` (tie-breaking by `catalogIndex`).
  - Across multiple sources in `scope == .all`, `Presentation.sourceRows(scope:sources:)` already groups `items` by `sourceID` in `sources` order while preserving item order within each source row.

## 7. Cross-client Contract

Keep `docs/contracts/library-search.json` unchanged (all 32 boolean match vectors continue to be verified as today).

Add `docs/contracts/library-search-ranking.json` and document it in `docs/contracts/README.md`. It holds:

1. **Tier & ranking cases:** each case gives a `query`, a list of candidate items (each with `id`, `title`, optional `aliases`, optional `volumes`, optional `authors`), and the `expectedOrder` of IDs. Vectors cover:
   - Full tier ladder for `oshi` (exact, whole-word prefix, prefix, whole-word, word-start, literal substring, compact exact, compact prefix, compact boundary, compact mid-word including `...o - shi...`).
   - Multi-occurrence whole-word promotion (`My Oshiete Oshi` beating `My Oshiete`).
   - Compact queries (`oshinoko` against `Oshinoko`, `[Oshi no Ko]`, `[Oshi no Ko] Vol. 1`, `The [Oshi no Ko] Guide`, `Hoshi no Ko`).
   - Multilingual/CJK cases (Japanese `花嫁` and `推し`, Korean `별빛도서관`, Latin accents `cafe`).
   - Punctuation-only queries (`-`, `%`).
   - Field priority within equal tiers (primary title > series alias > volume title > author) and match tier beating field priority (strong alias/author match beating weak compact mid-word primary title).
   - Natural numeric title tie-breaking (`Vol 1.5` before `Vol 1.10`).
2. **Wire-order interleaving cases:** sample `{ series, unfiled, order }` payloads (including interleaved series/unfiled, missing `order` fallback, and defensive handling of extra/unknown refs) verified by Web (`web/tests/contracts.test.ts`), iOS (`AppUITests`), and Rust (`taiyaku-serve` API tests).

Note: iOS local search does not store series aliases, so iOS contract tests skip the alias-only vector(s) (or filter cases marked with `requiresAliases: true`) while asserting every other ranking vector verbatim, and assert full wire-order parity on the wire-order cases.

## 8. Left to the Builder

- Internal module/helper layout in Rust (`crates/taiyaku-library/src/browse/search.rs`), Web (`web/src/library.ts`), and Swift (`LibrarySearch.swift`).
- SQL shape for distinguishing a series's primary display title from its aliases in `collect_hits` (must match `SERIES_TITLE`'s exact rule: `is_primary = 1`, else lowest `rowid`, else `sort_title`).
- Updating any existing unit/UI tests that assumed alphabetical order for search hits of differing match quality, and checking `docs/guide/reading.md` and `docs/status.md` per `AGENTS.md`.
