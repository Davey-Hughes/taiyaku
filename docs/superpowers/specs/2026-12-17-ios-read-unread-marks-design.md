# Web read/unread marks ↔ iOS (O915)

Marks made on the web ("Mark as read" / "Mark as unread") do not reach iOS series lists, and
iOS "Mark as unread" writes a page-1 progress row instead of clearing progress on the server.
Because Taiyaku work and series cards only report `unread` (no `progress` row in any edition)
and omit whether a work is finished, iOS cannot distinguish in-progress from finished volumes
without opening each reader: "Download Unread" fetches volumes already marked read on the web,
a web unread mark never clears local `reading_progress`, closing a reader overwrites the
server's unread badge with a local count, and iOS "Mark as unread" leaves page 1 on the server
and in Continue Reading.

This closes O915 on top of O916 (checked position saves, migration `v10_checked_position_saves`).

## Approaches

- **Add `finished` to `WorkCard` and `SeriesCard`, persist server read state + `remoteWorkID`
  on iOS, and route iOS marks through `POST /api/library/marks` (chosen).** Keeps existing
  `unread` fields unchanged for web's Unread chip and older clients, avoids fabricating
  synthetic `reading_progress` rows that would confuse O916's `knew` state, and matches web's
  multi-edition mark semantics.
- **Fetch `/api/works/{slug}/progress` per volume on series open.** Avoids a server field, but
  adds an N+1 fan-out on every series open and still leaves library grid badges wrong until
  every series is opened.
- **Redefine `unread` on the server to mean unfinished.** Breaks web's Unread chip
  (`unread == works` means "nothing started") and existing tests.

## Server API changes

Add `finished` alongside `unread`, derived with `finished::finished` exactly as `browse::home`
derives it (newest position per work in `updated DESC, edition` order with a current
`EndObservation` under the caller's full account grant, never `completed_at`):

- **`WorkCard.finished: bool`** (`crates/taiyaku-library/src/browse.rs`), serialized as
  `"finished": w.finished` in `work_json` (`crates/taiyaku-serve/src/library_api.rs`). Covers
  `/api/library/series` (`unfiled`), `/api/library/series/{id}` (`works`),
  `/api/library/works/{slug}`, `/api/library/search` (`unfiled`), `/api/library/home`
  (`continuing`, `added`, `read`), and SSR (`document.rs`).
- **`SeriesCard.finished: i64`** (`browse.rs`), serialized as `"finished": s.finished` in
  `series_json`. Counts visible non-missing works in the series (under `?library=` scope) whose
  newest position is finished under the caller's full `account` grant. Always
  `0 <= finished <= works`.
- **Keep `unread` unchanged** on both structs and JSON responses.
- **O85 statement budget, parameter ceiling, and snapshot invariants:**
  - Upgrade `works_of`'s `opens_by_work` query to select `(edition, at_*, end_observation)` in
    the same single `json_each(?)` statement, accepting an optional precomputed `&HashSet<i64>`
    so `home` and `one_series` share one `finished::finished` pass inside `one_snapshot`
    (guaranteeing `series.finished == works.filter(finished).count()`).
  - Chunk `finished::finished` by `MARK_BATCH` (400), matching `mark_resumes`, so large
    libraries never exceed SQLite's parameter ceiling.
  - In `series_cards`, map `done` work IDs to `series_id` with one `json_each(?)` grouped query
    (skipped when `done` is empty), preserving O(1) O85 statement invariance.
  - Never filter `WHERE end_observation IS NOT NULL` before taking the newest row per work: an
    older finished edition superseded by a newer mid-read edition is **not** finished.
- **Web & Rust compatibility:** Add optional `finished?: boolean` to `WorkCard` and
  `finished?: number` to `SeriesCard` in `web/src/library.ts` so all ~15 existing web test
  files constructing card fixtures stay valid unchanged. Update the three Rust struct literals
  in `crates/taiyaku-serve/src/library_api/tests.rs`.

## iOS storage, reconciliation & sync

### Schema and models (`v11_read_unread_marks`)

1. **`volumes` columns** (migration `v11_read_unread_marks` after `v10_checked_position_saves`):
   - `remoteWorkID INTEGER` from `WorkCard.id`, preserved via
     `COALESCE(excluded.remoteWorkID, volumes.remoteWorkID)` on partial writes.
   - `serverReadState TEXT` (`"unread"`, `"inProgress"`, `"finished"`, or `NULL` for
     non-Taiyaku, pre-refresh, or old servers where `finished == nil && unread == false`).
     Preserved on non-refresh partial writes (e.g. `prepareTaiyakuReader` updating `mediaKind`)
     and while a pending mark exists for that volume.
2. **`pending_library_marks` table** (`volumeID TEXT PRIMARY KEY`, `sourceID`, `remoteWorkID
   INTEGER`, `action TEXT` (`"read"` | `"unread"`), `updatedAt REAL`, indexed by `sourceID`).
   Last-write-wins per `volumeID` (offline Read → Unread collapses to one `"unread"` entry).
   Wiped on `deleteSource` and on source URL/kind/credential change in `storeSource`.
3. **DTOs & `CoreModels`:**
   - `TaiyakuWorkCardDTO.finished: Bool?` and `TaiyakuSeriesCardDTO.finished: Int?` (optional
     for old-server decoding).
   - `Volume` gains `remoteWorkID: Int64?` and `serverReadState: ServerReadState?` (hydrated by
     every `CatalogStore` volume fetch). Canonical finished predicate:
     `Volume.isFinished = progress?.isCompleted ?? (serverReadState == .finished)`.
   - `TaiyakuClient` maps `Series.unreadCount` to *unfinished*: `max(0, card.works - finished)`
     when `card.finished != nil` (`workCard.finished == true ? 0 : 1` for unfiled books),
     falling back to `card.unread` / `workCard.unread ? 1 : 0` when `finished == nil`.

### Marking Read / Unread (`AppEnvironment.markVolume(_:completed:)`)

- **Taiyaku sources (`remoteWorkID != nil` and source not flagged old-marks):**
  - Cancel in-flight `progressSyncTasks` and bump `progressSyncGeneration` for **all** editions
    of `volume.id`.
  - Delete all local `reading_progress` rows for `volume.id` across all editions, clear
    `pending_position_offers` and `position_known_saves` for `volume.id` (no stale mid-read
    turn races the mark, and no synthetic `reading_progress` row is fabricated for Read), set
    `serverReadState` to `.finished` or `.unread`, upsert `pending_library_marks`, recalculate
    series counts, and reload UI immediately.
  - Send `POST /api/library/marks` with `{"action": "read" | "unread", "works": [remoteWorkID],
    "series": []}` (server uses `deny_unknown_fields` and accepts Basic / API key auth).
  - Responses: `204` deletes the pending row; `404` flags source as legacy-marks (in memory,
    cleared on source edit/delete), drops the pending row, and falls back to legacy
    `PUT /api/works/{slug}/progress` (last page / page 0) — same fallback when
    `remoteWorkID == nil` (`/api/works`-only servers); `409` (`MarkError::Changed` —
    missing/withheld work, 0-page edition, unverified EPUB, or concurrent derive) retries once
    on immediate tap, then drops the pending row (never spin-retry), surfaces the error on
    user taps, and refreshes the series (`400` drops immediately); transport / 5xx stays queued.
- **OPDS and Local sources:** `completed == true` writes local `reading_progress(isCompleted:
  true)`; `completed == false` deletes **all** local `reading_progress` rows for `volume.id`
  (fixing OPDS/Local unread marks leaving page 1 in Continue Reading).

### Reconciliation, O916 interaction & multi-edition rules

- **Flush order:** Flush `pending_library_marks` for the source **before** `syncPendingProgress`
  and **before** `fetchCatalogSnapshot` (`fetchAndStoreCatalog`) and **before**
  `fetchSeriesVolumes` (`refreshSeriesDetail`).
- **Local page turn after offline mark (`saveProgress`):** Update `volumes.serverReadState` to
  match the local turn and delete any pending `.read` mark (superseded). Keep a pending
  `.unread` mark: flushing marks first clears prior server editions, and the turn's `PUT`
  (created with `knew: {}` after Mark as Unread cleared `position_known_saves`) lands with `204`.
- **On `refreshSeriesDetail` and `fetchCatalogSnapshot` (unfiled books)** (skip volumes with a
  row in `pending_library_marks`):

| Server card | `serverReadState` | Local `reading_progress` & O916 state |
|---|---|---|
| `finished == true` | `.finished` | No synthetic row. Delete `needsSync == 0 && isCompleted == 0` rows (clears Continue Reading; keeps synced `isCompleted == 1` `bookLocator`). Clear `position_known_saves` / offers if zero `needsSync == 1` rows remain. Leave `needsSync == 1` rows for O916 `409`. |
| `unread == true` | `.unread` | Delete all `needsSync == 0` rows across all editions (prevents an older synced edition resurfacing after O916 drops an unsynced one). Clear `position_known_saves` / offers only when zero `needsSync == 1` rows remain (preserving O916 `knew` for `409` clear-detection). Works on old servers too. |
| `finished == false && unread == false` | `.inProgress` | Leave local `reading_progress` untouched until reader open. |

- **Direct reader open (`prepareTaiyakuReader`):** When `detail != nil && progressFetchError ==
  nil`, an empty `remotePositions` (`204`) runs the Unread cleanup above; a non-empty response
  prunes `needsSync == 0` local rows whose `editionKey` exists in `detail.editions` but is
  absent from `remotePositions`, and updates `serverReadState` from the newest remote position
  (`.finished` if `end != nil`, else `.inProgress`).

### UI & reader-close badge calculation

- **`CatalogStore.recalculateSeriesCounts`:** Replace every `progressByVolume[$0]?.isCompleted
  != true` check (standalone `.book`, single-library, and multi-library hydrated branches) with
  `!(progressByVolume[$0]?.isCompleted ?? (serverReadStateByVolume[$0] == .finished))`.
  Unhydrated sibling libraries retain their server-reported `taiyaku_library_series.unreadCount`
  (`works - finished`), so closing a reader never clobbers server-finished counts on un-opened
  volumes.
- **`SeriesDetailView`, `LibraryView` & `VolumeProgressFormatter`:** Switch checkmarks, dimmed
  titles, `"Completed"` subtitle, `progressFraction`, `volumeProgressBar`, `unreadVolumes`
  (header count + "Download Unread"), and `nextReadableVolume` to `volume.isFinished`
  (preferring `progress != nil || serverReadState == .inProgress` for `nextReadableVolume`).
  Context menus in both views offer **"Mark as Read"** when `!volume.isFinished` and **"Mark as
  Unread"** when `volume.isFinished || volume.progress != nil || volume.serverReadState ==
  .inProgress` (in-progress volumes offer both).

## Verification

- **Rust:** Unit/API tests for `WorkCard.finished` and `SeriesCard.finished` across grid,
  `one_series`, `work`, `search`, `home`, `?library=` narrowing, multi-edition newest-wins
  (older finished + newer mid-read → `false`), `POST /api/library/marks` round-trips, and O85
  statement invariance with finished works.
- **Web:** `pnpm -C web test:coverage` + typecheck confirming optional `finished` breaks no
  existing web tests.
- **iOS (`TaiyakuKit` + Simulator):** Grid/series `works - finished` mapping & old-server
  fallback; web Read reconciliation (checkmarks, "Download Unread", Continue Reading cleanup,
  zero synthetic rows, O916 `409` preservation); web Unread reconciliation (multi-edition
  `needsSync == 0` cleanup, O916 `409` preservation, direct `prepareTaiyakuReader` `204`
  cleanup); `markVolume` Read/Unread via `/api/library/marks` (offline queue, toggle collapse,
  flush order, `404` fallback, `409` non-retry, OPDS/Local delete-all); reader-close badge
  preservation across un-opened volumes.
- **Real library smoke check** against `taiyaku serve` before merge.

## Left to the builder

Exact column/helper names in `CatalogStore`/`ProgressStore`, whether `pending_library_marks`
lives in `CatalogStore` or a dedicated store struct, retry backoff details for failed mark
flushes, and exact button ordering in context menus.
