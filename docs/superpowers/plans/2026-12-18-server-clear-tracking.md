# Server Clear Tracking (O928) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Record every mark-as-unread clear on the server and propagate clear knowledge across `/progress`, `/api/library/marks`, `WorkCard`, the shared contract, web, and iOS so offline finishes and all-offline/unanswered waiting turns cannot undo mark-as-unread.

**Architecture:** SQLite migration `052_progress_clear.sql` adds a persistent `progress_clear(user_id, work_id, clear_id)` table (`ON DELETE CASCADE`) upserted by `marks::write_target(Action::Unread)` and kept across later position writes. `GET`/`409` `/api/works/{work}/progress` and `WorkCard` include optional `cleared`, `POST /api/library/marks` returns `Taiyaku-Clear` on `204`, and `PUT` adds three-state `knew_clear` (omitted = pre-O928 client, `null` = knows no clear, `"<id>"` = knew that clear) checked in both `saves::judge` and `saves::judge_unlisted`.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`, `rusqlite`, `axum`), shared JSON contract (`docs/contracts/position-saves.json`), TypeScript/React (`web`, Vitest + Playwright), Swift (`TaiyakuKit`, GRDB, Swift Testing).

**Spec:** [docs/superpowers/specs/2026-12-18-server-clear-tracking-design.md](../specs/2026-12-18-server-clear-tracking-design.md)

## Global Constraints

- **Decision 4 preserved:** First-send finishes still omit `knew` (replacing a newer non-clear place elsewhere) and carry `save` + `knew_clear`, so they are refused only by an unknown clear (or arrival overtaking).
- **Pre-O928 client safety:** Omitting `knew_clear` on `PUT` skips the clear check so un-updated clients never hit a `409` loop.
- **Pre-O928 server & O915 compatibility:** `POST /api/library/marks` keeps its exact request body (`deny_unknown_fields`) and `204 No Content` status, returning the clear id only via response header `Taiyaku-Clear`. `GET` stays `204` when `positions` is empty and `cleared` is absent.
- **ID grammar:** `clear_id` and `knew_clear` use `SaveId` grammar: 1 to 64 ASCII chars of `A-Z a-z 0-9 _ -`. Malformed `knew_clear` returns `400`/`422`, never silently turns into omitted/unchecked.
- **O85 statement budget:** `WorkCard.cleared` is joined inside `browse`'s existing `cards` query (0 extra SQL statements).
- **Conventions:** Say "directory", never "folder"; no history comments (`scripts/check-comments.mjs`); no AI attribution trailers.
- **Hand-mutation rule:** Before trusting a new test, verify it fails against the defect it guards.

## Review Focus

1. **Snapshot consistency on `GET /progress`:** Reading `positions` and `progress_clear` in separate queries can observe a mismatched pair during a concurrent mark-unread; `get_progress` must read both inside `taiyaku_library::one_snapshot` (pinned in Task 2).
2. **Malformed `knew_clear` deserialization:** Invalid `knew_clear` (`""`, `"bad id"`, `123`, `{}`) must return `400`/`422` rather than deserializing as omitted (`None`) and bypassing the clear check (pinned in Task 2).
3. **Catalog refresh with queued local turns on iOS:** `recordCatalogClears` must skip any `volumeID` with a `pending_library_marks` row **or** an unsynced `reading_progress` row (`needsSync = 1`) so an offline session predating a clear cannot inherit the clear id before reconciling (pinned in Task 4 & Task 5).
4. **Offline mark-as-unread followed by offline reread on the same iOS device:** Flushing `pending_library_marks` (`Unread`) must record `Taiyaku-Clear` into both `position_known_clears` and any post-mark unsynced `reading_progress.knewClear` before `syncProgressEntry` sends `PUT` (pinned in Task 5).
5. **Two-way backward compatibility:** Pre-O928 `PUT` (omitted `knew_clear`) must still write over an active clear, and O928 `PUT` (`knew_clear: null`) must still succeed against a pre-O928 server stub that ignores unknown fields (pinned in Task 1, Task 2, Task 4).

---

## File Structure Map

- **Contract:** `docs/contracts/position-saves.json` — wire shapes plus server and client clear-tracking vectors shared by Rust, web, and iOS.
- **Server library (`crates/taiyaku-library/src/`):**
  - `schema/052_progress_clear.sql` (new), `schema.rs`, `schema/tests.rs` — `progress_clear` table and `SCHEMA_VERSION = 52`.
  - `saves.rs`, `saves/tests.rs` — `judge` / `judge_unlisted` clear check and contract loader.
  - `state.rs`, `state/tests.rs` — `progress_clear_in`, `put_checked_progress` (`knew_clear`, `Checked::Refused { positions, cleared }`).
  - `marks.rs`, `marks/tests.rs` — `marks::apply` returns `Result<Option<String>, MarkError>`, writes `progress_clear` on `Unread`.
  - `browse.rs`, `browse/tests.rs` — `WorkCard.cleared` via `LEFT JOIN progress_clear`.
  - `fold/tests.rs` — verify `fold::absorb` drops `from_work`'s clear without poisoning `into_work`.
- **Server HTTP (`crates/taiyaku-serve/src/`):**
  - `progress.rs`, `progress/tests.rs` — `Body.knew_clear`, `body_sent(positions, cleared)`, `store_checked` forwarding `knew_clear`.
  - `routes.rs`, `routes/tests.rs` — `get_progress` (`one_snapshot`, `204` vs `200`), `put_progress` (`NoProgress::Refused { positions, cleared }`).
  - `library_api/marks.rs`, `library_api.rs`, `library_api/tests.rs` — `Taiyaku-Clear` header on `204`, `work_json` `"cleared"` field.
- **Web (`web/`):**
  - `src/api.ts`, `src/library.ts`, `src/positionSaves.ts`, `src/App.tsx`, `src/BookReader.tsx`.
  - `tests/contracts.test.ts`, `tests/api.test.ts`, `tests/positionSaves.test.ts`, `tests/App.test.tsx`, `tests/BookReader.test.tsx`, `tests/positionSaves.browser.test.tsx`.
- **iOS (`clients/ios/Packages/TaiyakuKit/`):**
  - `Sources/CoreModels/PositionSaves.swift`, `Sources/Storage/DatabaseManager.swift`, `Sources/Storage/ProgressStore.swift`, `Sources/TaiyakuAPI/TaiyakuDTOs.swift`, `Sources/TaiyakuAPI/TaiyakuClient.swift`, `Sources/AppUI/AppRouter.swift`, `Sources/AppUI/ReaderProgressSession.swift` (check if offer/cleared passes through).
  - `Tests/CoreModelsTests/PositionSavesTests.swift`, `Tests/StorageTests/PositionSaveStorageTests.swift`, `Tests/StorageTests/ReadUnreadMarksStorageTests.swift`, `Tests/TaiyakuAPITests/PositionSaveContractTests.swift`, `Tests/TaiyakuAPITests/TaiyakuAPITests.swift`, `Tests/AppUITests/ProgressServerStub.swift` (or wherever stub lives), `Tests/AppUITests/ProgressServerStubContractTests.swift`, `Tests/AppUITests/CheckedPositionSaveProbeTests.swift`, `Tests/AppUITests/ReadUnreadMarksTests.swift`, `Tests/AppUITests/LiveServerCheckedSaveTests.swift`.
- **Docs:** `docs/status.md` (close O928), `docs/notes.md` (verification record).

---

### Task 1: Shared Contract & `taiyaku-library` Storage, Marks, Browse, and Judgment

**Files:**
- Modify: `docs/contracts/position-saves.json`
- Create: `crates/taiyaku-library/src/schema/052_progress_clear.sql`
- Modify: `crates/taiyaku-library/src/schema.rs:30-115`
- Modify: `crates/taiyaku-library/src/schema/tests.rs:1900-1915` (plus new test)
- Modify: `crates/taiyaku-library/src/saves.rs`
- Modify: `crates/taiyaku-library/src/saves/tests.rs`
- Modify: `crates/taiyaku-library/src/state.rs:620-740` (and add `progress_clear_in`)
- Modify: `crates/taiyaku-library/src/state/tests.rs`
- Modify: `crates/taiyaku-library/src/marks.rs:95-190`
- Modify: `crates/taiyaku-library/src/marks/tests.rs`
- Modify: `crates/taiyaku-library/src/browse.rs:220-270`, `1495-1585`
- Modify: `crates/taiyaku-library/src/browse/tests.rs`
- Modify: `crates/taiyaku-library/src/fold/tests.rs`

**Interfaces:**
- Produces:
  - `docs/contracts/position-saves.json`:
    - `wire.getClearedEmpty`: `{"positions":[],"cleared":"c1"}`
    - `wire.putWithClear`: `{"edition":"en","slot":11,"save":"p1","knew":{"en":["w1"]},"knew_clear":"c1"}`
    - `wire.putNullClear`: `{"edition":"en","slot":11,"save":"p1","knew":{},"knew_clear":null}`
    - `server[]` entries gain optional `"cleared": "c1"` (defaults to `null`) and `put` gains optional nullable `"knew_clear"` (omitted = `None`, `null` = `Some(None)`, `"c1"` = `Some(Some("c1"))`).
    - `client[]` entries gain optional `"cleared": "c1"` (defaults to `null`) and `save` gains optional `"knewClear": "c1" | null` (defaults to `null`).
  - `taiyaku_library::schema::SCHEMA_VERSION == 52` with table `progress_clear(user_id, work_id, clear_id)` (`PRIMARY KEY (user_id, work_id) WITHOUT ROWID`, `ON DELETE CASCADE` on `user(id)` and `work(id)`).
  - `taiyaku_library::saves::judge(positions: &[Position], cleared: Option<&str>, edition: &str, save: Option<&SaveId>, knew: &Knew, knew_clear: Option<Option<&SaveId>>, overtaken: bool) -> Verdict`
  - `taiyaku_library::saves::judge_unlisted(positions: &[Position], cleared: Option<&str>, edition: &str, save: Option<&SaveId>, knew_clear: Option<Option<&SaveId>>, overtaken: bool) -> Verdict`
  - `taiyaku_library::state::progress_clear_in(conn: &Connection, work_id: i64, user_id: i64) -> Result<Option<String>, String>`
  - `taiyaku_library::state::Checked::Refused { positions: Vec<Position>, cleared: Option<String> }`
  - `taiyaku_library::state::put_checked_progress(..., save: Option<&SaveId>, knew: Option<&Knew>, knew_clear: Option<Option<&SaveId>>, ...) -> Result<Checked, String>`
  - `taiyaku_library::marks::apply(...) -> Result<Option<String>, MarkError>`
  - `taiyaku_library::browse::WorkCard { ..., pub cleared: Option<String> }`

- [ ] **Step 1: Extend `docs/contracts/position-saves.json` with wire samples and clear-tracking server/client cases**

  Add:
  - Under `wire`: `getClearedEmpty` (`{"positions":[],"cleared":"c1"}`), `putWithClear`, `putNullClear` (keep existing `get`, `put`, `refusedEmpty` unchanged).
  - Under `server` (11 new cases, bringing total from 26 to 37):
    1. `cleared, knew empty and knew_clear null` (`stored: []`, `cleared: "c1"`, `put: { edition: "en", save: "p2", knew: {}, knew_clear: null }`, `verdict: "refuse"`).
    2. `cleared, knew_clear stale` (`stored: []`, `cleared: "c2"`, `knew: {}`, `knew_clear: "c1"`, `verdict: "refuse"`).
    3. `cleared, knew_clear matches` (`stored: []`, `cleared: "c1"`, `knew: {}`, `knew_clear: "c1"`, `verdict: "write"`).
    4. `cleared, knew_clear omitted (pre-O928 client)` (`stored: []`, `cleared: "c1"`, `knew: {}`, no `knew_clear`, `verdict: "write"`).
    5. `never cleared, knew_clear stale` (`stored: []`, `knew: {}`, `knew_clear: "c1"`, `verdict: "write"`).
    6. `cleared with post-clear reread, knew_clear null` (`stored: [{ edition: "en", save: "w2", finished: false }]`, `cleared: "c1"`, `knew: { en: ["w2"] }`, `knew_clear: null`, `verdict: "refuse"`).
    7. `no list (finish), cleared, knew_clear null` (`stored: []`, `cleared: "c1"`, no `knew`, `knew_clear: null`, `verdict: "refuse"`).
    8. `no list (finish), cleared with reread, knew_clear null` (`stored: [{ edition: "en", save: "w2", finished: false }]`, `cleared: "c1"`, no `knew`, `knew_clear: null`, `verdict: "refuse"`).
    9. `no list (finish), cleared, knew_clear matches over newer place` (`stored: [{ edition: "en", save: "w2", finished: false }]`, `cleared: "c1"`, no `knew`, `knew_clear: "c1"`, `verdict: "write"`).
    10. `no list (finish), cleared, knew_clear omitted (pre-O928 client)` (`stored: []`, `cleared: "c1"`, no `knew`, no `knew_clear`, `verdict: "write"`).
    11. `cleared, landed retry` (`stored: [{ edition: "en", save: "p2", finished: false }]`, `cleared: "c1"`, `knew: {}`, `knew_clear: null`, `put.save: "p2"`, `verdict: "landed"`).
  - Under `client` (10 new cases, bringing total from 18 to 28):
    1. `unknown clear, waiting turn with empty knew` (`answer: []`, `cleared: "c1"`, `knew: {}`, `knewClear: null`, `openReader: false`, `isNewest: true` -> `drop`).
    2. `unknown clear, waiting turn with only unconfirmed own` (`answer: []`, `cleared: "c1"`, `knew: { en: ["p1"] }`, `knewClear: null`, `unconfirmedOwn: { en: ["p1"] }`, `openReader: false`, `isNewest: true` -> `drop`).
    3. `unknown clear with post-clear reread, waiting turn/offline finish` (`answer: [{ edition: "en", save: "w2", finished: false, onScreen: false }]`, `cleared: "c1"`, `knew: {}`, `knewClear: null`, `openReader: false`, `isNewest: true` -> `drop`).
    4. `second clear after knowing first, waiting turn` (`answer: []`, `cleared: "c2"`, `knew: {}`, `knewClear: "c1"`, `openReader: false`, `isNewest: true` -> `drop`).
    5. `unknown clear, open reader, empty answer` (`answer: []`, `cleared: "c1"`, `knew: { en: ["w1"] }`, `knewClear: null`, `openReader: true`, `isNewest: true` -> `resend`, `dropEditions: ["en"]`).
    6. `unknown clear, open reader, empty answer, empty knew` (`answer: []`, `cleared: "c1"`, `knew: {}`, `knewClear: null`, `openReader: true`, `isNewest: true` -> `resend`, `dropEditions: []`).
    7. `unknown clear with post-clear reread, open reader` (`answer: [{ edition: "en", save: "w2", finished: false, onScreen: false }]`, `cleared: "c1"`, `knew: {}`, `knewClear: null`, `openReader: true`, `isNewest: true` -> `offer`, `edition: "en"`, `save: "w2"`).
    8. `unknown clear with other-edition non-finish, open reader` (`answer: [{ edition: "raw", save: "r2", finished: false, onScreen: false }]`, `cleared: "c1"`, `knew: {}`, `knewClear: null`, `openReader: true`, `isNewest: true` -> `resend`, `dropEditions: []`).
    9. `unknown clear with later own save in answer` (`answer: [{ edition: "en", save: "p2", finished: false, onScreen: false }]`, `cleared: "c1"`, `laterOwn: ["p2"]`, `knewClear: null`, `openReader: false`, `isNewest: false` -> `ignore`).
    10. `known clear matches, only unconfirmed own gone, waiting turn` (`answer: []`, `cleared: "c1"`, `knew: { en: ["p1"] }`, `knewClear: "c1"`, `unconfirmedOwn: { en: ["p1"] }`, `openReader: false`, `isNewest: true` -> `resend`, `dropEditions: ["en"]`).

- [ ] **Step 2: Write failing tests in `taiyaku-library` (`saves`, `schema`, `marks`, `state`, `browse`, `fold`)**

  - `saves/tests.rs`: update `Case`/`Put` deserializers to parse optional `cleared: Option<String>` and three-state `knew_clear: Option<Option<SaveId>>`, calling updated `judge` / `judge_unlisted` for all 37 contract cases.
  - `schema/tests.rs`: update `SCHEMA_VERSION` assertion to `52` and add test `progress_clear_cascades_on_work_and_user_delete`.
  - `marks/tests.rs`: add tests proving `Action::Unread` returns `Some(clear_id)` and writes `progress_clear` (including when `progress` was empty), replaces `clear_id` on a second unread mark, skips superseded works without writing `progress_clear` (returning `None` when all targets skipped), and `Action::Read` returns `None` and leaves `progress_clear` untouched.
  - `state/tests.rs`: add tests proving `put_checked_progress` refuses `knew_clear = Some(None)` and stale `knew_clear` with `Checked::Refused { positions, cleared: Some(id) }` on both listed turns and unlisted finishes, allows omitted `knew_clear = None`, allows matching `knew_clear = Some(Some(id))`, and preserves `progress_clear` after a successful write.
  - `browse/tests.rs`: add test proving `WorkCard.cleared` is `None` before unread, `Some(clear_id)` after `Action::Unread` (and remains `Some(clear_id)` after a later position save), and verify O85 statement count assertions stay unchanged.
  - `fold/tests.rs`: add test `absorb_drops_source_progress_clear_without_poisoning_target`.

- [ ] **Step 3: Run targeted `taiyaku-library` tests to verify failure**

  Run: `cargo test -p taiyaku-library saves:: schema:: marks:: state:: browse:: fold::`
  Expected: FAIL (compile error / missing migration / signature mismatch).

- [ ] **Step 4: Implement migration `052_progress_clear.sql` and library changes**

  - Create `crates/taiyaku-library/src/schema/052_progress_clear.sql` with `CREATE TABLE progress_clear (user_id INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE, work_id INTEGER NOT NULL REFERENCES work(id) ON DELETE CASCADE, clear_id TEXT NOT NULL, PRIMARY KEY (user_id, work_id)) WITHOUT ROWID;`.
  - Register `052_progress_clear.sql` in `schema.rs` and set `SCHEMA_VERSION = 52`.
  - Update `saves::judge` and `saves::judge_unlisted` with `clear_unknown` check directly after `landed(own, save)`.
  - Add `state::progress_clear_in(conn, work_id, user_id)` and update `state::Checked::Refused { positions, cleared }` and `state::put_checked_progress` to read `cleared` inside `held.tx` and pass it to `saves::judge` / `judge_unlisted`.
  - Update `marks::apply` to mint one random 32-char lowercase hex `clear_id` (via SQL `SELECT lower(hex(randomblob(16)))` inside `held.tx` or `RANDOM_SAVE_ID`) for `Action::Unread` when `!current.targets.is_empty()`, upsert `progress_clear` inside `write_target`, and return `Ok(clear_id)`.
  - Update `browse::WorkCard` (`pub cleared: Option<String>`) and `browse::cards` (`LEFT JOIN progress_clear pc ON pc.user_id = ? AND pc.work_id = w.id`, binding `user_id` in text order right after `listed_editions` and before `query.extra`). Update any `WorkCard` struct literals in `crates/taiyaku-library` (and fix `taiyaku-serve` compile call sites in Task 2).

- [ ] **Step 5: Run `taiyaku-library` tests to verify green**

  Run: `cargo test -p taiyaku-library`
  Expected: PASS (all `taiyaku-library` tests green, O85 statement count tests green).

- [ ] **Step 6: Commit Task 1**

  ```bash
  git add docs/contracts/position-saves.json crates/taiyaku-library/
  git commit -m "Record mark-as-unread clears and check knew_clear in taiyaku-library"
  ```

---

### Task 2: `taiyaku-serve` HTTP Protocol (`GET`/`PUT` Progress, `Taiyaku-Clear` Header, `WorkCard.cleared`)

**Files:**
- Modify: `crates/taiyaku-serve/src/progress.rs:115-260`
- Modify: `crates/taiyaku-serve/src/progress/tests.rs`
- Modify: `crates/taiyaku-serve/src/routes.rs:535-575`, `2198-2415`
- Modify: `crates/taiyaku-serve/src/routes/tests.rs`
- Modify: `crates/taiyaku-serve/src/library_api/marks.rs`
- Modify: `crates/taiyaku-serve/src/library_api.rs:73-115`
- Modify: `crates/taiyaku-serve/src/library_api/tests.rs`

**Interfaces:**
- Consumes: Task 1's `state::progress_clear_in`, `state::Checked::Refused { positions, cleared }`, `state::put_checked_progress(..., knew_clear, ...)`, `marks::apply() -> Result<Option<String>, MarkError>`, `browse::WorkCard.cleared`.
- Produces:
  - `GET /api/works/{work}/progress`: `204` when `positions.is_empty() && cleared.is_none()`, else `200 {"positions": [...], "cleared"?: "<id>"}` read inside `taiyaku_library::one_snapshot`.
  - `PUT /api/works/{work}/progress`: accepts optional nullable `knew_clear` (`None` = omitted, `Some(None)` = `null`, `Some(Some(SaveId))` = string; malformed returns `400`/`422`); `409` returns `{"positions": [...], "cleared"?: "<id>"}`.
  - `POST /api/library/marks`: `204 No Content`, with header `Taiyaku-Clear: <id>` when `marks::apply` returned `Some(id)`.
  - `WorkCard` JSON (`library_api::work_json`): includes `"cleared": "<id>"` when `Some`, omits key when `None`.

- [ ] **Step 1: Write failing HTTP tests in `taiyaku-serve`**

  - `routes/tests.rs`:
    - `get_progress_returns_204_before_clear_and_200_with_cleared_after_unread_mark` (also verifies `"cleared"` stays present after a subsequent `PUT` with matching `knew_clear`).
    - `put_progress_rejects_malformed_knew_clear` (`""`, `"bad id"`, `123`, `{}` all return `4xx` and write nothing — **Review Focus #2**).
    - `put_progress_refuses_unknown_knew_clear_for_turns_and_finishes_and_allows_omitted_knew_clear` (**Review Focus #5** + Decision 4: unlisted finish with matching `knew_clear` replaces newer place, unlisted finish with `knew_clear: null` gets `409` with `cleared`).
    - `put_progress_same_page_with_only_knew_clear_is_judged` (ensures `knew_clear.is_some()` sets `judged = true`).
    - `get_progress_reads_positions_and_clear_in_one_snapshot` (verifies `get_progress` opens `one_snapshot` — e.g. with a concurrent writer or verifying atomic consistency, **Review Focus #1**).
  - `library_api/tests.rs`:
    - `unread_mark_returns_204_with_taiyaku_clear_header_and_populates_work_card_cleared` (verifies `POST /api/library/marks` `unread` -> `204` + valid `Taiyaku-Clear` header, `read` -> `204` with no `Taiyaku-Clear` header, and `GET /api/library/series/{id}` `WorkCard` omits `cleared` before unread and includes matching `cleared` after unread).

- [ ] **Step 2: Run targeted `taiyaku-serve` tests to verify failure**

  Run: `cargo test -p taiyaku-serve routes:: library_api:: progress::`
  Expected: FAIL (compile error from `Checked::Refused` / `WorkCard.cleared` / missing header).

- [ ] **Step 3: Implement `taiyaku-serve` changes**

  - `progress.rs`:
    - Change `body_sent(positions: &[Position], cleared: Option<&str>) -> serde_json::Value` (only sets `"cleared"` key when `Some`).
    - Add `#[serde(default, deserialize_with = "optional_nullable")] pub(crate) knew_clear: Option<Option<SaveId>>` to `progress::Body`, where `optional_nullable` calls `Option::<SaveId>::deserialize(deserializer).map(Some)`.
    - Pass `knew_clear: Option<Option<&SaveId>>` through `store_checked` to `state::put_checked_progress`.
  - `routes.rs`:
    - Change `NoProgress::Refused { positions: Vec<taiyaku_library::Position>, cleared: Option<String> }` and serialize via `progress::body_sent(&positions, cleared.as_deref())`.
    - In `get_progress`, wrap `find_row` + `sent_in` + `state::progress_clear_in` in `taiyaku_library::one_snapshot(&conn)`, returning `204` only when `positions.is_empty() && cleared.is_none()`, else `200` with `body_sent`.
    - In `put_progress`, extract `knew_clear = body.knew_clear.take()`, set `judged = save.is_some() || knew.is_some() || knew_clear.is_some()`, forward `knew_clear.as_ref().map(|c| c.as_ref())` to `store_checked`, and map `Checked::Refused { positions, cleared }` to `NoProgress::Refused { positions, cleared }`.
  - `library_api/marks.rs`: attach `HeaderName::from_static("taiyaku-clear")` on `StatusCode::NO_CONTENT` when `marks::apply` returns `Ok(Some(clear_id))`.
  - `library_api.rs`: emit `"cleared"` in `work_json` when `w.cleared.is_some()`; update `WorkCard` test literals in `library_api/tests.rs`.

- [ ] **Step 4: Run `taiyaku-serve` and `taiyaku-library` tests**

  Run: `cargo test -p taiyaku-library -p taiyaku-serve`
  Expected: PASS (all tests green).

- [ ] **Step 5: Commit Task 2**

  ```bash
  git add crates/taiyaku-serve/
  git commit -m "Expose cleared and check knew_clear in taiyaku-serve progress and marks APIs"
  ```

---

### Task 3: Web Client (`api.ts`, `library.ts`, `positionSaves.ts`, Readers, Tests)

**Files:**
- Modify: `web/src/library.ts:55-95`
- Modify: `web/src/api.ts:545-710`
- Modify: `web/src/positionSaves.ts`
- Modify: `web/src/App.tsx` (progress read, `seed`, `putProgress`, `onConflict`, `markOfferDrawn`)
- Modify: `web/src/BookReader.tsx` (progress read, `seed`, `putProgress`, `onConflict`, `markOfferDrawn`)
- Modify: `web/tests/contracts.test.ts`
- Modify: `web/tests/api.test.ts`
- Modify: `web/tests/positionSaves.test.ts`
- Modify: `web/tests/App.test.tsx`, `web/tests/BookReader.test.tsx`, `web/tests/positionSaves.browser.test.tsx`

**Interfaces:**
- Consumes: Task 1's `docs/contracts/position-saves.json`, Task 2's wire protocol (`cleared`, `knew_clear`).
- Produces:
  - `web/src/library.ts`: `WorkCard.cleared?: string`
  - `web/src/api.ts`:
    - `ProgressState { positions: ServerPosition[]; cleared?: string }`
    - `PutProgressBody { ..., knew_clear?: string | null }`
    - `PutProgressResult = { kind: 'saved' } | { kind: 'conflict'; positions: ServerPosition[]; cleared?: string }`
    - `getProgressState(work: string): Promise<ProgressState>` (keep `getProgressPositions` delegating to `(await getProgressState(work)).positions` for unchanged callers)
  - `web/src/positionSaves.ts`:
    - `RefusalCase` gains `cleared?: string | null` and `save.knewClear?: string | null`
    - `PreparedSave` gains `readonly turnKnewClear: string | null` and `wire: { save: string; knew?: KnewMap; knew_clear?: string | null }`
    - `SessionConflict` `'offer'` branch gains `cleared?: string`
    - `PositionSaveSession.seed(positions, shown, cleared?: string)`
    - `PositionSaveSession.onConflict(prepared, answer, isOnScreen, cleared?: string)`
    - `PositionSaveSession.markOfferDrawn(offered, answer, refusedEdition, cleared?: string)`

- [ ] **Step 1: Write failing web contract, unit, and reader tests**

  - `web/tests/contracts.test.ts`: extend `PositionSavesContract` with `getClearedEmpty`, `putWithClear`, `putNullClear`, optional `cleared` / `knewClear`, and assert all 28 client cases pass `classifyRefusal`.
  - `web/tests/api.test.ts`: test `getProgressState` on `204` (`{ positions: [] }`), `200 {"positions":[],"cleared":"c1"}`, malformed `cleared` (non-string or empty string throws), and `putProgress` `409` returning `cleared` + serializing `knew_clear: null` vs `"c1"`.
  - `web/tests/positionSaves.test.ts`: test `PositionSaveSession` seeding `cleared` (even on `shown: { kind: 'none' }`), attaching `knew_clear` on regular turns and finishes (while still omitting `knew` on first finish send), learning `cleared` on `409` `resend` / `acceptOnScreen` / `markOfferDrawn`, and omitting `knew_clear` on `oldServer`.
  - `web/tests/App.test.tsx` & `web/tests/BookReader.test.tsx`: test opening a volume that returns `200 {"positions":[],"cleared":"c1"}` sends `knew_clear: "c1"` on the first turn, and a `409 {"positions":[],"cleared":"c2"}` in an open reader resends with `knew_clear: "c2"`.
  - `web/tests/positionSaves.browser.test.tsx`: add browser test verifying a live turn after another device marks unread (`409 {"positions":[],"cleared":"c1"}`) resends with `knew_clear: "c1"` and succeeds.

- [ ] **Step 2: Run web tests to verify failure**

  Run: `pnpm -C web test -- tests/contracts.test.ts tests/api.test.ts tests/positionSaves.test.ts`
  Expected: FAIL on new contract cases and missing exports.

- [ ] **Step 3: Implement web changes**

  - `web/src/library.ts`: add optional `cleared?: string` to `WorkCard`.
  - `web/src/api.ts`: implement `parseProgressState` validating `positions` and optional non-empty string `cleared`; add `getProgressState`; carry `cleared` on `409` `conflict` result and `knew_clear?: string | null` on `PutProgressBody`.
  - `web/src/positionSaves.ts`: update `classifyRefusal` to the 7-row priority table in the spec (`clearUnknown = cleared != null && cleared !== knewClear`; Row 2 `clearUnknown && !openReader` -> `drop`; Row 5 `clearUnknown` -> `isNewest ? resend(goneEditions) : drop`; Row 6 keeps `allGoneUnconfirmedOwn` only when `!clearUnknown`); track `knownClear: string | null` in `PositionSaveSession` (attached as `knew_clear` on both turns and finishes when `!this.oldServer`, updated on `seed`, `acceptOnScreen`, `resend`, and `markOfferDrawn`).
  - `web/src/App.tsx` & `web/src/BookReader.tsx`: switch initial progress fetch to `getProgressState`, pass `cleared` into `saveSession.seed`, `saveSession.onConflict`, and `saveSession.markOfferDrawn` (storing `cleared` on banner conflict state).

- [ ] **Step 4: Run web unit, jsdom, typecheck, and browser tests**

  Run: `pnpm -C web typecheck && pnpm -C web test:coverage && pnpm -C web test:browser -- tests/positionSaves.browser.test.tsx`
  Expected: PASS (all green).

- [ ] **Step 5: Commit Task 3**

  ```bash
  git add web/
  git commit -m "Track server cleared id and send knew_clear in web readers"
  ```

---

### Task 4: iOS Models, SQLite `v14`, and `TaiyakuAPI` (`TaiyakuKit`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/PositionSaves.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/DatabaseManager.swift:500-515`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/ProgressStore.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/Storage/CatalogStore.swift` (if `deleteSource` wipes `position_known_clears` — check where `position_known_saves` is wiped!)
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuDTOs.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/TaiyakuClient.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/PositionSavesTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/PositionSaveStorageTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/StorageTests/ReadUnreadMarksStorageTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/PositionSaveContractTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/TaiyakuAPITests.swift`

**Interfaces:**
- Consumes: Task 1's `docs/contracts/position-saves.json`, Task 2's HTTP wire format.
- Produces:
  - `CoreModels`:
    - `PositionSaveRefusalSave` gains `public let knewClear: String?` (default `nil`)
    - `PositionSaveRefusalCase` gains `public let cleared: String?` (default `nil`)
    - `PositionSaveCheck.classifyRefusal(_:)` matches all 28 client contract cases
  - `Storage`:
    - Migration `v14_position_clear_tracking`: `reading_progress.knewClear TEXT`, `pending_position_offers.offeredClearedID TEXT`, `position_known_clears(volumeID TEXT PRIMARY KEY, sourceID TEXT NOT NULL, clearID TEXT NOT NULL, seq INTEGER NOT NULL DEFAULT 0)` + `idx_position_known_clears_sourceID`
    - `PendingProgressSaveMetadata` gains `public let knewClear: String?` (default `nil`)
    - `PendingPositionOffer` gains `public let offeredClearedID: String?` (default `nil`)
    - `ProgressStore`:
      - `fetchKnownClear(volumeID: String) throws -> String?`
      - `recordServerClearKnown(volumeID: String, sourceID: String, clearID: String, seqFloor: Int64 = 0) throws`
      - `applyOwnUnreadClear(volumeID: String, sourceID: String, clearID: String) throws` (upserts `position_known_clears` AND updates `reading_progress.knewClear = clearID WHERE volumeID = ? AND needsSync = 1`)
      - `recordCatalogClears(_ clears: [(volumeID: String, clearID: String)], sourceID: String) throws` (upserts `position_known_clears` ONLY for volumes with NO `pending_library_marks` row AND NO `reading_progress` row with `needsSync = 1`, never mutating `reading_progress.knewClear` — **Review Focus #3**)
      - `clearKnownClears(forSourceID sourceID: String) throws` (called in `CatalogStore.deleteSource` and source URL/credential invalidation; NOT called by `clearCheckedSaveState` in `reconcileServerReadStates`)
      - `updatePendingTurnMetadata(..., newKnewClear: String? = nil, ...)`
  - `TaiyakuAPI`:
    - `TaiyakuWorkCardDTO` gains `public let cleared: String?`
    - `TaiyakuProgressResponseDTO` gains `public let cleared: String?`
    - `TaiyakuPutProgressRequestDTO` gains `public let knewClear: KnewClearWire?` (or `Optional<String?>` / dedicated enum `.absent | .null | .id(String)` so `encode(to:)` omits the key when `.absent`, encodes `"knew_clear": null` when `.null`, and `"knew_clear": "<id>"` when `.id` — never confusing omitted vs `null`!)
    - `TaiyakuProgressState { public let positions: [TaiyakuPositionDTO]; public let cleared: String? }`
    - `TaiyakuPutProgressResult.conflict(TaiyakuProgressState)` (or `.conflict(positions:cleared:)` — choose `TaiyakuProgressState` consistently across Task 4 & Task 5)
    - `TaiyakuClient.fetchProgressState(work: String) async throws -> TaiyakuProgressState` (keep `fetchPositions` delegating for convenience)
    - `TaiyakuPostLibraryMarksResult.applied(clearID: String?)` parsing `HTTPURLResponse.value(forHTTPHeaderField: "Taiyaku-Clear")` on `204`
    - `TaiyakuCatalogSnapshot` and `TaiyakuSeriesDetailHydration` (wherever `fetchCatalogSnapshot` / `fetchSeriesVolumes` return hydrated cards) carry `clearedByVolumeID: [String: String]`

- [ ] **Step 1: Write failing iOS tests in `CoreModelsTests`, `StorageTests`, and `TaiyakuAPITests`**

  - `PositionSaveContractTests.swift`: decode `getClearedEmpty`, `putWithClear`, `putNullClear`, and assert all 28 client contract cases pass `PositionSaveCheck.classifyRefusal`.
  - `PositionSaveStorageTests.swift`: test `v14` migration, `knewClear` round-trip on `reading_progress`, `offeredClearedID` round-trip on `pending_position_offers`, `recordServerClearKnown` + `fetchKnownClear`, `applyOwnUnreadClear` updating unsynced `reading_progress.knewClear`, `recordCatalogClears` skipping volumes with `needsSync = 1` or `pending_library_marks` (**Review Focus #3**), `reconcileServerReadStates` preserving `position_known_clears`, and `deleteSource` wiping `position_known_clears`.
  - `TaiyakuAPITests.swift`: test `TaiyakuWorkCardDTO.cleared` decoding, `fetchProgressState` decoding `204` vs `200 {"positions":[],"cleared":"c1"}`, `TaiyakuPutProgressRequestDTO` JSON encoding of `.absent` (key omitted) vs `.null` (`"knew_clear":null`) vs `.id("c1")`, `putProgress` `409` returning `cleared`, and `postLibraryMarks` returning `.applied(clearID: "c1")` from `Taiyaku-Clear` header vs `.applied(clearID: nil)` when absent.

- [ ] **Step 2: Run targeted SwiftPM tests to verify failure**

  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "PositionSaveContractTests|PositionSavesTests|PositionSaveStorageTests|TaiyakuAPITests"`
  Expected: FAIL (compile error / missing fields).

- [ ] **Step 3: Implement `CoreModels`, `Storage`, and `TaiyakuAPI` changes**

  - Update `PositionSaves.swift` (`classifyRefusal` 7-row priority order matching `docs/contracts/position-saves.json`).
  - Add `v14_position_clear_tracking` in `DatabaseManager.swift` and implement `ProgressStore` clear methods + wipe in `CatalogStore.deleteSource` (grep `position_known_saves` in `Sources/` to ensure every cleanup site also wipes `position_known_clears`).
  - Update `TaiyakuDTOs.swift` and `TaiyakuClient.swift` with `KnewClearWire`, `TaiyakuProgressState`, `WorkCard.cleared`, `clearedByVolumeID` on catalog/series hydration structs, and `Taiyaku-Clear` header parsing on `204` (validate with `PositionSaveID.isValid`, treating invalid header values as `nil`).
  - Note: Update call sites in `AppRouter.swift` only minimally if needed to compile `TaiyakuAPITests` (since `TaiyakuKit` tests build target-by-target, `CoreModelsTests`, `StorageTests`, and `TaiyakuAPITests` don't depend on `AppUI`!).

- [ ] **Step 4: Run targeted SwiftPM tests to verify green**

  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "PositionSaveContractTests|PositionSavesTests|PositionSaveStorageTests|ReadUnreadMarksStorageTests|TaiyakuAPITests"`
  Expected: PASS (all green).

- [ ] **Step 5: Commit Task 4**

  ```bash
  git add clients/ios/Packages/TaiyakuKit/Sources/CoreModels/ clients/ios/Packages/TaiyakuKit/Sources/Storage/ clients/ios/Packages/TaiyakuKit/Sources/TaiyakuAPI/ clients/ios/Packages/TaiyakuKit/Tests/CoreModelsTests/ clients/ios/Packages/TaiyakuKit/Tests/StorageTests/ clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/
  git commit -m "Add iOS clear-tracking models, v14 storage migration, and API support"
  ```

---

### Task 5: iOS Sync, Marks, Catalog Refresh, Stub, Probes & Loopback Tests (`AppUI`)

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/ReaderProgressSession.swift` (if offer/known-clear hooks live there — grep `PendingPositionOffer` / `recordServerPositionKnown`)
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/ProgressServerStub.swift` (or test file holding `ProgressServerStub`)
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/ProgressServerStubContractTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/CheckedPositionSaveProbeTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/ReadUnreadMarksTests.swift`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/LiveServerCheckedSaveTests.swift` (or wherever `LiveServerCheckedSaveTests` lives)

**Interfaces:**
- Consumes: Task 4's `ProgressStore` clear methods, `TaiyakuProgressState`, `KnewClearWire`, `TaiyakuPostLibraryMarksResult.applied(clearID:)`, `clearedByVolumeID`.
- Produces: End-to-end iOS clear tracking across reader open, turn capture, background sync, `409` refusal handling, `POST /api/library/marks` flush, catalog/series refresh, and full `ProgressServerStub` parity with all 37 server contract cases.

- [ ] **Step 1: Locate `ProgressServerStub` and `LiveServerCheckedSaveTests`, then write failing `AppUITests`**

  - Update `ProgressServerStubContractTests.swift` to load all 37 server contract cases (including `cleared` and three-state `knew_clear`, checking both `409` body's `cleared` and `204` vs `200` on `GET`).
  - Add deterministic `AppUITests` (in `ReadUnreadMarksTests.swift` and/or `CheckedPositionSaveProbeTests.swift`):
    1. `offlineFinishDoesNotUndoMarkAsUnread`: phone reads offline and finishes -> web marks unread (`c1`) -> phone reconnects -> gets `409` -> offline finish is dropped, server stays empty/unread.
    2. `offlineFinishDoesNotOverwritePostClearReread`: phone reads offline and finishes -> web marks unread (`c1`) and reads to page 5 -> phone reconnects -> gets `409` -> offline finish is dropped, server page 5 stands.
    3. `offlineFinishStillReplacesNewerPlaceWithoutClear`: phone reads offline and finishes -> web reads to page 5 (no mark unread) -> phone reconnects -> `204`, finish wins (Decision 4).
    4. `allOfflineWaitingTurnDoesNotUndoMarkAsUnread`: phone reads entirely offline (`knew: {}`) -> web marks unread (`c1`) -> phone reconnects -> dropped.
    5. `singleUnansweredSaveWaitingTurnDoesNotUndoMarkAsUnread`: phone sends save 1 (drops response, in `unconfirmedOwn`), turns to page 2 -> web marks unread (`c1`) -> phone reconnects -> gets `409` with `cleared: c1` -> dropped instead of resending `{}`.
    6. `onlineAndOfflineSelfMarkUnreadFollowedByOfflineRereadSucceeds`: both (a) online Mark as Unread (`Taiyaku-Clear: c1`) then go offline and read, and (b) offline Mark as Unread + offline reread then reconnect (**Review Focus #4**) -> flush receives `c1`, updates pending turn's `knewClear`, `PUT` returns `204`!
    7. `catalogRefreshSeedsWorkCardClearedForOfflineDownloadRead`: web marks unread (`c1`) -> iOS refreshes series/catalog (`WorkCard.cleared = c1`) -> goes offline without opening online -> reads/finishes -> reconnects -> `204` accepted! AND a sibling case where iOS already had a queued `needsSync = 1` turn before the refresh -> refresh does NOT seed `c1`, pre-clear turn is still dropped (**Review Focus #3**).
  - Add a live loopback test in `LiveServerCheckedSaveTests` exercising real `taiyaku serve`: web `POST /api/library/marks` (`unread`) -> iOS offline finish and all-offline waiting turn get `409 {"positions":[],"cleared":"..."}` and drop, plus self-mark-unread + offline reread succeeds.

- [ ] **Step 2: Run `AppUITests` to verify failure**

  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "ProgressServerStubContractTests|ReadUnreadMarksTests"`
  Expected: FAIL.

- [ ] **Step 3: Implement `AppRouter.swift`, `ReaderProgressSession.swift`, and `ProgressServerStub` changes**

  - `AppRouter.swift`:
    - Wipe `position_known_clears` wherever source URL/credentials change (`clearKnownClears(forSourceID:)` alongside `clearCheckedSaveState` / source wipe).
    - Snapshot `knewClear = try? progressStore.fetchKnownClear(volumeID:)` when recording local turns/finishes into `reading_progress` (via `PendingProgressSaveMetadata`).
    - In `syncProgressEntry`: compute `knewClearToSend: KnewClearWire`: if `useCheckedSaves && !isOldServer`, send `metadata.knewClear.map(KnewClearWire.id) ?? .null` (for BOTH regular turns AND first-send finishes!), else `.absent`.
    - In `handleCheckedSaveConflict`: pass `answer.cleared` and `evaluatedMetadata.knewClear` to `PositionSaveCheck.classifyRefusal`; record `answer.cleared` into `position_known_clears` on `.drop`, `.resend` (rebuilding `newKnewClear`), and `.acceptOnScreen`; store `answer.cleared` in `PendingPositionOffer.offeredClearedID` on `.offer` and record it in `position_known_clears` when the offer is drawn (`onDrawn`).
    - In `prepareTaiyakuReader`: switch to `fetchProgressState`; pass `remoteState.cleared` into the local `classifyRefusal` loop for waiting editions, and record `remoteState.cleared` in `position_known_clears` when opening the reader (not on background fetches).
    - In `sendLibraryMark`: handle `.success(.applied(let clearID))`; when `mark.action == .unread`, if let `clearID`, call `progressStore.applyOwnUnreadClear(volumeID: mark.volumeID, sourceID: source.id, clearID: clearID)`.
    - In `refreshSeriesDetail` and `fetchAndStoreCatalog`: call `progressStore.recordCatalogClears(clearedPairs, sourceID: source.id)` right beside `reconcileServerReadStates`.
  - `ProgressServerStub`: store `clearedBySlug: [String: String]`, update `markUnread` / `POST /api/library/marks` to mint a clear id and emit `Taiyaku-Clear` on `204`, return `200 {"positions":[],"cleared":"..."}` on empty cleared `GET`, include `cleared` on non-empty `GET`, `409`, and `WorkCard`, and enforce three-state `knew_clear` in `PUT` matching `saves::judge` / `saves::judge_unlisted`.
  - `CheckedPositionSaveProbeTests`: enable clear-tracking assertions (including offline finish vs web mark-unread) and verify 0 lost finishes, 0 undone clears, 0 stale holds.

- [ ] **Step 4: Run full `TaiyakuKit` test suite (including probes and live loopback test)**

  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit`
  Expected: PASS (0 failures, 0 plist leaks).

- [ ] **Step 5: Commit Task 5**

  ```bash
  git add clients/ios/Packages/TaiyakuKit/
  git commit -m "Wire iOS clear tracking across progress sync, marks, and catalog refresh"
  ```

---

### Task 6: Full Gate, Real-Library Check, and Documentation (`status.md` & `notes.md`)

**Files:**
- Modify: `docs/status.md` (close `O928`, update open-item counts & Rust/web/iOS test figures)
- Modify: `docs/notes.md` (append dated verification record for O928)

**Interfaces:**
- Consumes: Tasks 1–5 complete and committed on the feature branch.
- Produces: Verified branch ready for whole-branch review and PR.

- [ ] **Step 1: Hand-mutation spot checks**

  Verify each key new guard actually fails when mutated (and restore immediately):
  1. Skip `clear_unknown` in `saves::judge_unlisted` -> `saves::tests` and `routes::tests` fail.
  2. Omit `Taiyaku-Clear` header in `library_api/marks.rs` -> `library_api/tests.rs` fails.
  3. Skip `clearUnknown && !openReader` in `web/src/positionSaves.ts` and `PositionSaves.swift` -> contract tests fail on both web and iOS.
  4. Skip `needsSync = 1` exclusion in `ProgressStore.recordCatalogClears` -> `PositionSaveStorageTests` fails.

- [ ] **Step 2: Real-library check**

  Run `taiyaku serve` from this branch against a scratch copy of a real library (if `TAIYAKU_CORPUS` or local test library is available; otherwise a real-structure scanned library with CBZ and EPUB), exercising:
  - `POST /api/library/marks` (`unread`) -> `204` + `Taiyaku-Clear` header
  - `GET /api/library/series/{id}` -> `WorkCard.cleared` present
  - `GET /api/works/{slug}/progress` -> `200 {"positions":[],"cleared":"..."}`
  - `PUT` offline finish (`knew_clear: null`, no `knew`) -> `409 {"positions":[],"cleared":"..."}`
  - `PUT` with matching `knew_clear` -> `204` and `GET` returns position + `cleared`
  - Pre-O928 `PUT` (no `knew_clear`) -> `204`

- [ ] **Step 3: Update `docs/status.md` and `docs/notes.md`**

  - In `docs/status.md`:
    - Close `O928` (`[x]`, rewrite row with what was done, what tests hold it, hand-mutations, and what remains).
    - Add `O928` to the "are now closed ... leaving" sentence and decrement the open counts there and in "What remains: the N open items" under "What comes next".
    - Update the Rust test count (`scripts/status-test-count.mjs` checks it) and web test counts.
  - In `docs/notes.md`: append `"Server clear tracking for checked position saves (O928, 2026-12-18)"` recording what was built, measured test counts, probe results, live server check, hand-mutations, and what was not tested.

- [ ] **Step 4: Run the full local gate & iOS suite**

  Send full gate output to a scratch log (`${XDG_STATE_HOME:-$HOME/.local/state}/agents/taiyaku/o928-server-clear-tracking/scratch/check-all.log`) without piping `check-all.sh` through `tail`:
  - Run `scripts/check-all.sh > "<log>" 2>&1` and check exit code + quote the exact last line (`all green` or `all green, except NOT MEASURED: ...`).
  - Run `swift test --package-path clients/ios/Packages/TaiyakuKit > "<swift-log>" 2>&1` and check exit code + summary.
  - Verify `scripts/check-comments.mjs` and `scripts/status-test-count.mjs` pass cleanly.

- [ ] **Step 5: Commit Task 6**

  ```bash
  git add docs/status.md docs/notes.md
  git commit -m "Close O928 and record clear-tracking verification"
  ```
