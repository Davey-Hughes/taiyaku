# Server clear tracking for checked position saves (O928)

Marking a volume as unread on one device should never be undone by an offline
finish or an offline/unanswered waiting turn arriving later from another
device. Today `marks::write_target(Action::Unread)` deletes the user's
`progress` rows without leaving a tombstone, so `saves::judge` cannot tell
"never opened" from "marked unread":

1. An offline finish omits `knew` on its first send (preserving Decision 4 of
   `2026-12-16-checked-position-saves-design.md`) and overwrites the empty
   server state.
2. An all-offline waiting turn sends `knew: {}`, which passes against `[]`.
3. A waiting turn whose only earlier save got no answer gets `409 {"positions": []}`,
   cannot distinguish a clear from an undelivered save because every gone id is
   in `unconfirmed_own`, and resends with `knew: {}`.

This design closes `O928` by recording each mark-as-unread clear on the server
and carrying clear knowledge across the wire, contract, web, and iOS.

## Goals, non-goals, and anti-goals

**Goals:**
- An offline finish or waiting turn (all-offline, or with only unconfirmed own
  saves) that did not know about a mark-as-unread is refused with `409` and
  dropped rather than undoing the clear.
- A pre-clear offline finish also cannot overwrite a post-clear reread started
  on another device.
- An open reader turning a page (or finishing) after another device marked
  unread still learns the clear from `409` and resends (spec Decision 2).
- A device that marks a volume unread itself (online or offline) and then
  rereads offline knows its own clear so its reread is not dropped.
- Preserve two-way compatibility with pre-O928 clients and pre-O928 servers.

**Non-goals:**
- Changing Decision 4 for non-clear races: an offline finish still replaces a
  newer *place* on another device when no unknown clear stands in between
  (tracked separately in `O930`).
- Fixing `O929` (web tab closed during its first turns) or `O930` (cross-edition
  opening and remaining reader edge cases).
- Exporting or importing clear ids (same as `save_id`).

**Anti-goals:**
- Trapping a pre-O928 iOS app or cached web tab in an infinite `409` retry loop
  on a previously cleared volume.
- Changing `POST /api/library/marks` from `204` to `200` (which breaks O915 iOS
  clients that treat `200` as a sign-in proxy redirect) or adding request body
  fields that pre-O928 servers reject via `#[serde(deny_unknown_fields)]`.

## Approaches

- **Approach A — Persistent `progress_clear` tombstone + explicit `knew_clear`
  (chosen).** Migration `052_progress_clear.sql` adds
  `progress_clear(user_id, work_id, clear_id)` (`ON DELETE CASCADE`).
  `marks::write_target(Unread)` upserts a fresh random `clear_id` and keeps the
  row even after later position writes. `GET`/`409` include `"cleared": "<id>"`
  when a row exists, `POST /api/library/marks` stays `204` with a
  `Taiyaku-Clear` header, and `PUT` adds optional nullable `knew_clear`.
  Closes both empty-clear and clear-then-reread races with the same wire
  surface, and keeps pre-O928 clients/servers compatible.
- **Approach B — Ephemeral `progress_clear` deleted on next position write.**
  Same wire shape as A, but `upsert_live_progress` and `mark_read` delete the
  `progress_clear` row so `cleared` only appears when `positions` is empty.
  Rejected because if device 1 marks unread and starts rereading to page 5, the
  tombstone is gone and a pre-clear offline finish from device 2 still
  overwrites that reread.
- **Sentinel row in `progress` or encoding clears inside `knew` (rejected).**
  A sentinel row leaks into every query over `progress` (`browse`, `finished`,
  `next_volume`, `fold`, `export`, `account`). Encoding clears in `knew` cannot
  preserve Decision 4 for finishes (which omit `knew` on first send) and cannot
  separate pre-O928 `knew: {}` from clear-aware clients.

## What davey decided vs. builder calls

**Decided by davey:**
1. Keep Decision 4: an offline finish still replaces a newer place elsewhere
   and is only refused and dropped by an unknown mark-as-unread.
2. Build Approach A (persistent `progress_clear` + explicit `knew_clear`).
3. Include optional `cleared` on `WorkCard` (via `LEFT JOIN progress_clear` in
   `browse.rs`, 0 extra SQL statements) and persist it into iOS
   `position_known_clears` during catalog/series refresh without altering
   `knewClear` on already-queued `needsSync = 1` turns, so refreshing +
   Download / Download Unread + reading offline without opening online works.

**Design calls (made here, flagged for review):**
1. **Single PR** covering server, `docs/contracts/position-saves.json`, web,
   and iOS so all three test suites stay in lockstep against the shared
   contract.
2. **Response header `Taiyaku-Clear` on `POST /api/library/marks` `204`**
   (rather than a `200` JSON body or a request body field) to preserve O915
   clients and pre-O928 servers while letting the marking device know its own
   clear.
3. **One shared `clear_id` per `marks::apply` `Unread` call** (applied to every
   non-superseded target work in that batch) so a single `Taiyaku-Clear` header
   covers single-work and series marks alike.
4. **Do not carry `progress_clear` on `fold::absorb`:** let `ON DELETE CASCADE`
   drop `from_work`'s clear row so folding a cleared duplicate into an active
   work never causes spurious refusals on devices that only knew `into_work`.
5. **Drop pre-clear waiting turns/finishes even when a post-clear reread exists**
   (`clearUnknown && !openReader` -> `drop`), while an open reader (`openReader: true`)
   offers the post-clear position if one exists and otherwise learns `cleared`
   and resends.
6. **Keep `position_known_clears` across `reconcileServerReadStates` on iOS**
   (only clearing it on `deleteSource` or source URL/credential change) so a
   library refresh after opening a cleared volume does not erase the known
   clear before an offline reread.

## The protocol

### `GET /api/works/{work}/progress` and `409 Conflict`

The JSON envelope gains one optional string field, `cleared`:

```json
{ "positions": [], "cleared": "9f3b...a1" }
```

- When a `progress_clear` row exists for `(user_id, work_id)`, `"cleared"` is
  included with that `clear_id` (1 to 64 characters of `A-Z a-z 0-9 _ -`, same
  grammar as `SaveId`).
- When no `progress_clear` row exists, `"cleared"` is omitted.
- `GET` returns `204 No Content` only when `positions` is empty **and**
  `cleared` is absent. When `positions` is empty and `cleared` is present,
  `GET` returns `200 OK` with `{"positions": [], "cleared": "<id>"}`.
- `409 Conflict` always returns the exact body `GET` would return for that
  account and transaction snapshot (including `"cleared"` whenever present).
- Both existing web (`web/src/api.ts`) and existing iOS (`TaiyakuClient.swift`)
  already decode `200 {"positions": [], ...}` as an empty position list and
  ignore unknown JSON keys.

### `PUT /api/works/{work}/progress`

Adds one optional, nullable key `knew_clear`:

```json
{ "edition": "en", "slot": 11, "save": "p1",
  "knew": { "en": ["w1"] }, "knew_clear": "c1" }
```

Three wire states:
- **Key omitted:** pre-O928 or unchecked client. The server skips the clear
  check (preventing `409` loops on un-updated clients).
- **`"knew_clear": null`:** clear-aware client that knows of no clear on this
  work. Refused with `409` if the server holds any `clear_id`.
- **`"knew_clear": "<id>"`:** clear-aware client that knew clear `<id>`.
  Refused with `409` if the server holds a *different* `clear_id`; accepted if
  the server holds `<id>` or holds no clear.
- A malformed `knew_clear` (empty string, invalid characters, length > 64,
  wrong JSON type) is refused as a malformed body (`400`/`422`), never turned
  into an unchecked save.

First-send finishes from O928 clients still omit `knew` (Decision 4) and send
`save` + `knew_clear`. Retries of a finish after `mayHaveArrived` send `save` +
`knew` + `knew_clear`.

Sending `knew_clear` to a pre-O928 server is safe because `progress::Body`
ignores unknown keys.

### `POST /api/library/marks`

- Request body is unchanged (`{ "action", "works", "series" }`).
- Response status remains `204 No Content`.
- When `action == "unread"` writes at least one non-superseded work, the server
  adds header `Taiyaku-Clear: <clear_id>` naming the random id written to
  `progress_clear` for every target work in that request.
- When `action == "read"` or every target work was skipped as superseded, the
  header is omitted.

### `WorkCard` (`/api/library/*`)

- `WorkCard` (`taiyaku-library::browse::WorkCard`, serialized by
  `taiyaku-serve::library_api` across series, unfiled, home, detail, and search
  responses) gains an optional string field `cleared`, omitted from JSON when
  `None` (`skip_serializing_if = "Option::is_none"`).
- Populated by `LEFT JOIN progress_clear pc ON pc.user_id = ? AND pc.work_id = w.id`
  inside `browse`'s single work-card query (`cards`), adding 0 SQL statements
  (preserving O85 statement budgets).
- Pre-O928 clients ignore the unknown field; pre-O928 servers omit it.

## Server

### Storage (`052_progress_clear.sql`)

Bump `SCHEMA_VERSION` from 51 to 52 and add:

```sql
CREATE TABLE progress_clear (
  user_id  INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  work_id  INTEGER NOT NULL REFERENCES work(id) ON DELETE CASCADE,
  clear_id TEXT NOT NULL,
  PRIMARY KEY (user_id, work_id)
) WITHOUT ROWID;
```

- `marks::write_target` for `Action::Unread` runs:
  1. `DELETE FROM progress WHERE user_id = ?1 AND work_id = ?2`
  2. `INSERT INTO progress_clear (user_id, work_id, clear_id) VALUES (?1, ?2, ?3) ON CONFLICT(user_id, work_id) DO UPDATE SET clear_id = excluded.clear_id`
  This runs for every non-superseded `Unread` target work in `current.targets`,
  even if `DELETE FROM progress` removed 0 rows (protecting works that were
  only read offline).
- `marks::apply` generates one fresh random 32-char lowercase hex `clear_id`
  per `Action::Unread` call (valid `SaveId` grammar) and returns
  `Result<Option<String>, MarkError>` (`Some(clear_id)` when `Action::Unread`
  wrote >= 1 target, `None` otherwise).
- `upsert_live_progress`, `put_save_id`, `Action::Read`, `follow::mark_read`,
  renumbering, re-keying, and `import` leave `progress_clear` untouched.
- `fold::absorb` leaves `progress_clear` alone (`from_work`'s rows cascade-delete
  with `from_work`). `export` ignores `progress_clear`.

### Judgment (`taiyaku-library::saves` and `state::put_checked_progress`)

Add `cleared: Option<&str>` and `knew_clear: Option<Option<&SaveId>>` to
`saves::judge` and `saves::judge_unlisted` (plus `KnewClear` or `Option<Option<SaveId>>`
in `progress::Body` and `state::put_checked_progress`).

```rust
let clear_unknown = match (knew_clear, cleared) {
    (Some(known), Some(stored)) => known.map(SaveId::as_str) != Some(stored),
    _ => false,
};
```

In `saves::judge` (`knew` present):
1. `landed(own, save)` -> `Verdict::Landed` (a retry of a save that landed
   cannot predate a clear, because a clear deletes `progress`).
2. `clear_unknown` -> `Verdict::Refuse`.
3. Existing 5 rows unchanged.

In `saves::judge_unlisted` (`knew` absent):
1. `landed(own, save)` -> `Verdict::Landed`.
2. `clear_unknown` -> `Verdict::Refuse`.
3. `overtaken` -> `Verdict::Refuse`.
4. Otherwise -> `Verdict::Write`.

In `routes::put_progress`:
- `let judged = save.is_some() || knew.is_some() || knew_clear.is_some();`
- `state::put_checked_progress` reads `cleared = state::progress_clear_in(&held.tx, work_id, user_id)?`
  inside the same `IMMEDIATE` write transaction as `shown(&held.tx)` and returns
  `Checked::Refused { positions, cleared }` on refusal.
- `routes::get_progress` reads `positions` (`sent_in`) and `cleared`
  (`state::progress_clear_in`) in one read snapshot (`one_snapshot`) so the
  pair is consistent even under a concurrent mark-unread.

**Server promises (unchanged + extended):**
1. `204` to a save with `save` still means the stored position carries its id,
   or did when the save landed.
2. After a `409`, a new save listing the ids in `positions` and setting
   `knew_clear` to the `cleared` in the answer (or `null` if absent) is
   accepted unless something was stored or cleared in between.

## Clients

### What counts as known for `cleared`

- **Opening a reader:** the `cleared` id returned by `GET /api/works/{work}/progress`
  on open is known immediately, even if `positions` is empty or the reader
  opens at a different place (the clear happened before this open).
- **An offer:** `cleared` from the `409` response becomes known once the offer
  is drawn (alongside the offered position), or immediately on `acceptOnScreen`
  or `openReader` `resend`.
- **Own mark-as-unread:** the `Taiyaku-Clear` header returned by
  `POST /api/library/marks` (`action: "unread"`) is known immediately for every
  marked volume.
- **Catalog/series refresh (`WorkCard.cleared`, iOS):** a catalog or series
  refresh records each card's `cleared` into `position_known_clears` for
  *future* offline turns/downloads, without modifying `knewClear` on any
  already-queued `needsSync = 1` turn (so pre-clear offline turns are still
  refused and dropped, while post-refresh Download / Download Unread -> offline
  reads succeed).
- **Background `/progress` reads:** a background `GET /progress` does not make
  `cleared` known.

### Refusal classification (`docs/contracts/position-saves.json`, web, iOS)

Extend `RefusalCase` with:
- `cleared: string | null` (the server's `cleared` from the `409` body, `null`
  when absent)
- `save.knewClear: string | null` (the `knew_clear` sent by this save)

Let `clearUnknown = cleared !== null && cleared !== save.knewClear`.

Priority order (first row that fits):

| Priority | Condition | Action |
|---|---|---|
| 1 | `answer` holds a save id in `laterOwn` | `ignore` |
| 2 | `clearUnknown && !openReader` | `drop` |
| 3 | `thisUnknown && thisPos.onScreen && !newestUnknownFinishOther` | `acceptOnScreen` |
| 4 | `newestUnknownFinishOther \|\| thisUnknown` | `offer` |
| 5 | `clearUnknown` (here `openReader` is `true`) | `isNewest ? resend(dropEditions: goneEditions) : drop` |
| 6 | `goneEditions.length > 0` (here `clearUnknown` is `false`) | `((openReader \|\| allGoneUnconfirmedOwn) && isNewest) ? resend(dropEditions: goneEditions) : drop` |
| 7 | Overtaken | `isNewest ? resend(dropEditions: []) : drop` |

Notes on this order:
- All 18 existing contract cases have `cleared: null, knewClear: null`, so
  `clearUnknown` is `false` and their verdicts are unchanged.
- In Row 2, a waiting turn or offline finish (`openReader: false`) with an
  unknown clear is always dropped — even when `save.knew` is `{}`, even when
  all gone ids are in `unconfirmedOwn`, and even when `answer` now holds a
  post-clear reread.
- In Row 6, `allGoneUnconfirmedOwn` still resends when `cleared` is `null` (an
  earlier save truly never arrived and no mark-as-unread happened).
- On `resend`, `acceptOnScreen`, and `drop`, the client records the server's
  `cleared` (when non-null) as known; on `offer`, it records `cleared` when the
  offer is drawn (`markOfferDrawn` / `PendingPositionOffer`).

### Web (`web/src/`)

- `api.ts`: Add `ProgressState = { positions: ServerPosition[]; cleared?: string }`
  (or return `cleared?: string` alongside `positions` from `getProgressState`
  and `PutProgressResult`'s `conflict` branch). Validate `cleared` as an
  optional non-empty string if present. Add `knew_clear?: string | null` to
  `PutProgressBody`.
- `positionSaves.ts`:
  - `PositionSaveSession` stores `knownClear: string | null = null` (reset in
    `seed`).
  - `seed(positions, shown, cleared?)` sets `this.knownClear = cleared ?? null`.
  - `beginSave` snapshots `turnKnewClear = this.knownClear` and includes
    `knew_clear: turnKnewClear` on `wire` whenever `!this.oldServer` (for both
    ordinary turns and finishes).
  - `onConflict(prepared, answer, isOnScreen, cleared?)` passes `cleared` and
    `prepared.turnKnewClear` to `classifyRefusal`; updates `this.knownClear` on
    `acceptOnScreen` and `resend`, and carries `cleared` in `SessionConflict`
    `'offer'` so `markOfferDrawn` records it once the banner draws.
- `App.tsx` and `BookReader.tsx`: Pass `cleared` from initial `GET` into
  `saveSession.seed` and from `409` into `saveSession.onConflict` and
  `saveSession.markOfferDrawn`.

### iOS (`clients/ios/Packages/TaiyakuKit/`)

- **Storage (`v14_position_clear_tracking`):**
  - Add nullable `knewClear TEXT` column to `reading_progress` (the clear id
    known when that pending turn was captured).
  - Add nullable `offeredClearedID TEXT` column to `pending_position_offers`
    (so an offline-relaunch offer carries `cleared` until drawn).
  - Add table `position_known_clears(volumeID TEXT PRIMARY KEY, sourceID TEXT NOT NULL, clearID TEXT NOT NULL, seq INTEGER NOT NULL DEFAULT 0)` with index on `sourceID`.
  - Wipe `position_known_clears` on `deleteSource` and source URL/credential
    change (same places as `position_known_saves`).
  - Do **not** wipe `position_known_clears` in `clearCheckedSaveState` called
    by `reconcileServerReadStates` (so library refresh does not forget a known
    clear).
- **API (`TaiyakuAPI`):**
  - Decode optional `cleared: String?` on `TaiyakuWorkCardDTO` (and optional
    `cleared?: string` on `web/src/library.ts`'s `WorkCard`).
  - Decode optional `cleared: String?` on `TaiyakuProgressResponseDTO` and
    return `(positions, cleared)` (e.g. `TaiyakuProgressState`) from
    `fetchProgressState` and `.conflict(TaiyakuProgressState)` from
    `putProgress`.
  - Encode `knew_clear` explicitly (`null` vs `"<id>"`) on `PUT` whenever
    clear-aware (not omitted for old servers when `useCheckedSaves` is true;
    omitted when `isOldServer` or `isPreUpgrade`).
  - `TaiyakuPostLibraryMarksResult.applied(clearID: String?)` reads optional
    `Taiyaku-Clear` header from the `204` response.
- **Sync & marks (`AppRouter.swift`, `ProgressStore.swift`):**
  - During `fetchAndStoreCatalog` and `refreshSeriesDetail`: pass each card's
    optional `cleared` into `ProgressStore` (updating `position_known_clears`
    for volumes without a queued `pending_library_marks` row, and **never**
    mutating `knewClear` on already-queued `needsSync = 1` turns).
  - When opening a reader (`prepareTaiyakuReader`): pass fetched `cleared` into
    both the local `classifyRefusal` check for any waiting editions (dropping
    pre-clear waiting turns immediately!) and the opened reader's known clear
    (`recordServerClearKnown`).
  - When a local turn or finish is recorded: snapshot current known `clearID`
    into `reading_progress.knewClear`.
  - In `syncProgressEntry`: send `knew_clear` on both ordinary turns and
    first-send finishes (`includeKnewClear = useCheckedSaves && !isOldServer`).
    Note: for a pre-upgrade row (`isPreUpgrade`), wait until upgraded as today.
  - On `409` (`handleCheckedSaveConflict`): pass `answer.cleared` and
    `evaluatedMetadata.knewClear` to `classifyRefusal`.
    - On `.drop`: record `answer.cleared` in `position_known_clears`, delete
      the refused local row (with `ifSaveID`), clear pending offers, and if
      `answer.positions.isEmpty` and no local progress remains, mark
      `serverReadState = .unread` and recalculate unread count.
    - On `.resend`: record `answer.cleared`, rebuild `newKnew` + `newKnewClear`,
      and resend.
    - On `.acceptOnScreen`: record `answer.cleared` alongside the accepted save.
    - On `.offer`: persist `answer.cleared` on `PendingPositionOffer`; record
      it in `position_known_clears` once the offer is drawn (`onDrawn`).
  - In `sendLibraryMark` on `.success(.applied(let clearID))` for
    `mark.action == .unread`: if `clearID` is non-null, call
    `progressStore.recordServerClearKnown(volumeID:sourceID:clearID:)` **and**
    update `knewClear = clearID` on any existing unsynced `reading_progress`
    rows for that `volumeID` (those rows were necessarily created after the
    local unread mark deleted prior rows, so an offline mark-unread followed by
    an offline reread carries the new clear id when synced).

## Verification

1. **Contract (`docs/contracts/position-saves.json`):**
   - Update `wire` samples with `cleared` / `knew_clear` (including
     `refusedClearedEmpty`: `{"positions":[],"cleared":"c1"}`).
   - Add server cases: unknown clear with `knew: {}`, unknown clear with
     known `save`, unknown clear with stale `knew_clear: "c1"` vs `"c2"`,
     matching `knew_clear: "c1"`, omitted `knew_clear` (pre-O928 client) over
     active clear, unlisted (finish) with unknown `knew_clear: null`, unlisted
     with matching `knew_clear: "c1"`, unlisted with omitted `knew_clear`,
     landed retry over existing clear, and unknown clear when another position
     exists.
   - Add client cases: unknown clear + waiting turn (`knew: {}`, `unconfirmedOwn`
     only, and non-empty post-clear reread `answer`), unknown clear + open
     reader (empty `answer` -> resend; non-empty `answer` -> offer; other-edition
     non-finish `answer` -> resend), unknown clear + `laterOwn` -> ignore,
     matching `knewClear` + `unconfirmedOwn` only -> resend, second clear `c2`
     after knowing `c1`.
   - Verify Rust (`taiyaku-library`), web (`contracts.test.ts`), and iOS
     (`PositionSaveContractTests`, `ProgressServerStubContractTests`) all load
     and pass every case.
2. **Server tests (`taiyaku-library` & `taiyaku-serve`):**
   - Migration `052` upgrade and foreign-key cascade on work/user delete.
   - `marks::apply` writes `progress_clear` for `Unread` (including already-empty
     works), skips superseded works, returns `Taiyaku-Clear` header on `204`,
     and leaves `progress_clear` untouched on `Read`.
   - `GET /api/works/{work}/progress` returns `204` when never cleared and
     `200 {"positions": [], "cleared": "<id>"}` after mark-unread, and still
     includes `"cleared"` after a subsequent save.
   - `PUT` rejects malformed `knew_clear`, allows omitted `knew_clear` (pre-O928),
     refuses unknown `knew_clear` on both listed turns and unlisted finishes,
     and accepts matching `knew_clear`.
   - `browse` / `library_api`: `WorkCard.cleared` populated via `LEFT JOIN` with
     unchanged O85 statement count, omitted in JSON when `None`, present after
     `Action::Unread`.
   - `fold::absorb` drops `from_work`'s `progress_clear` without poisoning
     `into_work`.
3. **Web tests (`web/tests/`):**
   - `api.test.ts`, `positionSaves.test.ts`, `App.test.tsx`, `BookReader.test.tsx`,
     and `positionSaves.browser.test.tsx`: seeding `cleared` from `GET`,
     sending `knew_clear` on turns and finishes, learning `cleared` on `409`
     resend / `acceptOnScreen` / banner draw.
4. **iOS tests (`TaiyakuKit`):**
   - `StorageTests`: `v14` migration, `position_known_clears` CRUD, source
     delete / credential-change wipe, preservation across
     `reconcileServerReadStates`.
   - `TaiyakuAPITests`: `cleared` decoding on `GET`/`409`, explicit `null` vs
     omitted `knew_clear` encoding, `Taiyaku-Clear` header parsing on `204`.
   - `AppUITests` & `CheckedPositionSaveProbeTests`: update `ProgressServerStub`
     with clear tracking; add deterministic tests for offline finish vs
     mark-as-unread, offline finish vs mark-as-unread + reread, all-offline
     waiting turn vs mark-as-unread, single-unanswered-save waiting turn vs
     mark-as-unread, catalog/series refresh seeding `WorkCard.cleared`
     (post-refresh offline read succeeds while pre-clear queued turn is still
     dropped), and online/offline self-mark-unread followed by offline reread;
     run the randomized probe suite and live loopback test against real
     `taiyaku serve`.
5. **Gate & real-library run:** Run `scripts/check-all.sh`, `swift test`, and
   a live check against a copy of a real library before merging; update
   `docs/status.md` (close O928) and `docs/notes.md`.

## Left to the builder

Exact Rust/TypeScript/Swift helper names and module splits, exact SQLite
query structure inside `state.rs` and `ProgressStore.swift`, and exact
parameter/DTO signatures as long as the wire shapes, contract cases, and
compatibility guarantees above hold.
