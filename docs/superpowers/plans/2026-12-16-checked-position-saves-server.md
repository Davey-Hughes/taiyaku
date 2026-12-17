# Checked position saves, server PR: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A progress save that says which positions it knew about is refused when it would replace one it did not know.

**Architecture:** Every `progress` row gets the id of the save that wrote it. A pure function judges a save against the positions the account is shown, and `state.rs` asks it inside the write transaction that already orders saves. The route sends ids in `GET`, reads `save` and `knew` in `PUT`, and answers a refusal with 409 and the current positions.

**Tech Stack:** Rust, rusqlite, Axum, serde. No new dependency.

**Spec:** [Checked position saves](../specs/2026-12-16-checked-position-saves-design.md), "The protocol", "Server" and the server line of "Verification". The web and iOS PRs get plans of their own.

## Global Constraints

- `save`: 1 to 64 characters of `A-Z a-z 0-9 _ -`. `knew`: ids by edition, at most 64 in all. `{}` means nothing known. Without the key the save is not checked.
- A refusal is **409** with the body a `GET` would give, or `{"positions": []}`. A `GET` with nothing stored stays 204.
- A client that sends neither key sees no change: same bodies accepted, same statuses, same arrival order.
- The check sees only positions `GET` would show the account.
- 204 to a checked save means the stored position carries its id. After a 409, a new save that lists exactly the ids in the answer is accepted, unless something was stored or cleared in between.
- Comments say why, never history (`scripts/check-comments.mjs`). Say "directory", never "folder".
- See each new test fail before the code exists. Then apply the defect it names by hand, watch it fail, and restore (docs/ci.md, "Hand-mutation, and the two ways it lies").

## Review Focus

1. `"knew": null`, a 65-character id or 65 ids: refused as a malformed body, never saved unchecked. (Task 4)
2. An account that is shown part of a work: never refused over a hidden row, and the 409 does not name one. (Task 4)
3. A save that landed, was replaced by another device and is sent again: refused, not written over the newer place. (Task 2)
4. A library from before the upgrade: every position has an id at once, and the first checked save that lists it lands. (Tasks 1 and 4)
5. A refused save changes nothing: slot, page, end evidence, `updated`, `read_count` and the recorded arrival stay. (Task 3)

---

### Task 1: Every stored position carries an id

**Files:**
- Create: `crates/taiyaku-library/src/schema/050_progress_save_id.sql`
- Modify: `crates/taiyaku-library/src/schema.rs` (`SCHEMA_VERSION`, `MIGRATIONS`), `state.rs` (`upsert_progress`, `read_progress`, `progress_in`), `lib.rs` (`Position`), `progressdoc.rs:99`, `fold.rs` (`move_positions`), `follow.rs` (`land`, the `How::Copy` insert)
- Test: `schema/tests.rs`, `state/tests.rs`, `fold/tests.rs`, `follow/tests.rs`, `export/tests.rs` in the same crate; `crates/taiyaku-serve/src/routes/tests.rs`

**Interfaces:**
- Produces: column `progress.save_id TEXT`; `Position.save: Option<String>`, serialized as `save` and left out when `None`, filled by `progress_anchored_in` and `progress_anchored_for_reader` and `None` from every other read, as `at` is.

Migration 49 is `main`'s reading direction, so this one is 50.

- [ ] **Step 1: Write the failing tests**
  - `migration_50_gives_every_position_an_id_of_its_own`: two rows at schema 49 with `updated`, `read_count`, the four `at_` columns and `end_observation` set. Afterwards both ids are 32 lowercase hex characters, they differ, and every other column is as it was.
  - `every_write_of_a_position_gives_it_a_new_id` in `state/tests.rs`: `put_progress_at`, then `put_progress_in_order` twice on the same slot; three different ids. Add the read mark to `marks/tests.rs` and `mark_read` to `follow/tests.rs` the same way.
  - `a_renumbered_position_keeps_its_id`: extend one existing test each for a fold's `UPDATE progress SET slot`, a stamp's re-key and `keep_position_end_identity`.
  - `a_moved_position_takes_its_id_along` in `fold/tests.rs`: onto a free edition the id arrives unchanged; onto a held one the id is the newer row's. In `follow/tests.rs`, the same for `How::Move` and `How::Copy`.
  - `an_exported_progress_document_names_no_save` in `export/tests.rs`: the text holds no `save` key.
  - `the_progress_read_sends_each_positions_save` in `routes/tests.rs`, module `narrowing`: each position in `sent_positions` has the `save_id` read by SQL.
- [ ] **Step 2: Run them and see them fail**

  Run: `cargo test -p taiyaku-library --lib -- migration_50 position save` and `cargo test -p taiyaku-serve --lib the_progress_read_sends_each_positions_save`
  Expected: no such column `save_id`, or no field `save`.
- [ ] **Step 3: Write the migration**

```sql
-- The id of the save that wrote each position, which a later save names to
-- show it knew of it.
ALTER TABLE progress ADD COLUMN save_id TEXT;
UPDATE progress SET save_id = lower(hex(randomblob(16)));
```

- [ ] **Step 4: Store, carry and read the id**

  `upsert_progress` inserts `lower(hex(randomblob(16)))` and sets `save_id = excluded.save_id` on conflict. `move_positions` names `save_id` in the insert, the select and the `DO UPDATE`; `land`'s copy names it in both lists.
- [ ] **Step 5: Run the tests again, then both crates' `position`, `progress`, `fold::`, `follow::`, `marks::`, `schema::` and `export::` tests**

  Expected: PASS, apart from tests that also fail on `origin/main` on this machine; name those.
- [ ] **Step 6: Commit** `Give every stored position the id of its save`

### Task 2: Judge a save against what is stored

**Files:**
- Create: `crates/taiyaku-library/src/saves.rs`, `crates/taiyaku-library/src/saves/tests.rs`, `docs/contracts/position-saves.json`
- Modify: `crates/taiyaku-library/src/lib.rs` (`pub mod saves;`), `docs/contracts/README.md` (table row)

**Interfaces:**
- Consumes: `Position.save` from Task 1.
- Produces, in `taiyaku_library::saves`:

```rust
pub struct SaveId(String);            // Deserialize refuses anything outside the limits above
impl SaveId { pub fn as_str(&self) -> &str }

pub struct Knew(BTreeMap<String, BTreeSet<String>>); // likewise; every id within SaveId's limits
impl Knew { pub fn has(&self, edition: &str, save: &str) -> bool }

pub enum Verdict { Landed, Write, Refuse }

/// `positions` newest first, as `GET` answers them. `overtaken`: a save or
/// mark that arrived later is already written.
pub fn judge(positions: &[Position], edition: &str, save: Option<&SaveId>, knew: &Knew, overtaken: bool) -> Verdict
```

- [ ] **Step 1: Write the contract.** `wire` holds a `GET` answer, a `PUT` body and the empty refusal, in the spec's shapes. `server` holds these cases, each `{name, stored: [{edition, save, finished}], overtaken, put: {edition, save, knew}, verdict}` with `stored` newest first. The clients' cases come with the web PR.

| Name | Stored | Overtaken | `put` on `en`, save `p2`, knew | Verdict |
|---|---|---|---|---|
| nothing stored, nothing known | none | no | `{}` | write |
| the known place | en w1 | no | en: w1 | write |
| another device's place | en w2 | no | en: w1 | refuse |
| nothing known over a place | en w1 | no | `{}` | refuse |
| its own earlier save, unanswered | en p1 | no | en: w1, p1 | write |
| a retry that had landed | en p2 | no | en: w1 | landed |
| a retry that had landed, overtaken | en p2 | yes | en: w1 | landed |
| a retry replaced since | en w3 | no | en: w1 | refuse |
| cleared | none | no | en: w1 | refuse |
| cleared, then read in another edition | raw r2 | no | en: w1 | refuse |
| first save in an edition | raw r1 | no | raw: r1 | write |
| a newer place in another edition | raw r2, en w1 | no | en: w1, raw: r1 | write |
| an unknown finish in another edition | raw r2 finished, en w1 | no | en: w1 | refuse |
| a known finish in another edition | raw r2 finished, en w1 | no | en: w1, raw: r2 | write |
| an older unknown finish in another edition | en w1, raw r2 finished | no | en: w1 | write |
| the id known in the wrong edition | en w1 | no | raw: w1 | refuse |
| overtaken by a save it knew | en p1 | yes | en: p1 | write |
| overtaken in another edition | raw r2, en w1 | yes | en: w1 | refuse |
| overtaken in another edition it knew | raw r2, en w1 | yes | en: w1, raw: r2 | write |
| overtaken by a clear, nothing known | none | yes | `{}` | refuse |

- [ ] **Step 2: Write the failing tests**
  - `every_contract_case_is_judged_as_written`: loads the JSON with `include_str!`, asserts it is not empty, and names the case on failure.
  - `a_position_without_an_id_counts_as_known`: `Position.save` is `None` on the edition; `Write`. No client could name it, so refusing would never end.
  - `an_id_outside_the_limits_is_refused`: `""`, 65 characters, `"a b"`, `"é"` fail to parse; 64 characters of the allowed set parse. The same four inside `Knew`.
  - `more_than_64_known_ids_are_refused`: 64 over two editions parse, 65 do not.
- [ ] **Step 3: Run** `cargo test -p taiyaku-library --lib saves::`. Expected: does not compile, then fails.
- [ ] **Step 4: Implement** `judge` as the spec's table, in its order.
- [ ] **Step 5: Run again.** Expected: PASS. Swap two rows of the order and drop the `overtaken` row by hand; a contract case must fail each time.
- [ ] **Step 6: Commit** `Judge a position save by the positions it knew`

### Task 3: Check inside the write transaction

**Files:**
- Modify: `crates/taiyaku-library/src/state.rs` (near `ProgressWrite` and `put_progress_in_order_with_end`), `marks.rs:184` for the new parameter
- Test: `crates/taiyaku-library/src/state/tests.rs`, `marks/tests.rs`; `crates/taiyaku-serve/src/document/tests.rs:826` for the new parameter

**Interfaces:**
- Consumes: `SaveId`, `Knew`, `judge`.
- Produces, in `state`:

```rust
pub enum Put<'a> {
    Place(&'a Progress),
    /// The page is on no slot now and the row already names it: store the id alone.
    SamePage { edition: &'a str, at: &'a MemberPage },
}
pub enum Checked { Stored, Refused(Vec<Position>) }

pub fn put_checked_progress(
    conn: &Connection, order: &ProgressOrder, arrival: Arrival,
    work_id: i64, user_id: i64,
    put: Put<'_>, save: Option<&SaveId>, knew: &Knew, numbering: Numbering<'_>,
    shown: impl FnOnce(&Transaction<'_>) -> Result<Vec<Position>, String>,
    observe: impl FnOnce(&Transaction<'_>, Option<&MemberPage>) -> Result<Option<EndObservation>, String>,
) -> Result<Checked, String>
```

  `put_progress_in_order_with_end`, `upsert_live_progress` and `upsert_progress` gain `save: Option<&SaveId>`; `None` keeps the random id.

- [ ] **Step 1: Write the failing tests**
  - `a_refused_save_changes_nothing`: a finished position with `read_count` 3; a save that knew another id answers `Refused` with exactly what `shown` returned. Every column of the row is as before, and an unchecked save that arrived before the refused one is still written.
  - `a_checked_save_stores_its_id_and_its_evidence`: `Stored`, `save_id` is the save's, `end_observation` is what `observe` gave.
  - `a_landed_retry_writes_nothing`: `updated` set back by SQL first; the second call answers `Stored`, `updated` stays, `observe` panics if asked.
  - `a_readers_own_saves_end_at_the_newest_in_either_landing_order`: s1 knew w, s2 knew w and s1. Landing s1, s2 and landing s2, s1 both end at s2, for both orders of arrival. The s1 that lands second is `Refused`.
  - `an_arrival_never_goes_back`: arrivals a < b < c. A checked save at c, a checked save at a that knew it (`Stored`), then an unchecked save at b: `Superseded`.
  - `a_save_overtaken_by_a_mark_is_refused` in `marks/tests.rs`: a mark as unread that arrived later, then a save that knew nothing: `Refused` with no positions. A mark as read in another edition: `Refused`, the finish listed.
  - `the_same_page_takes_only_the_id`: `SamePage` changes `save_id` and no other column. If the row names another page by then: `Refused`.
- [ ] **Step 2: Run** `cargo test -p taiyaku-library --lib state:: marks::`. Expected: does not compile, then fails.
- [ ] **Step 3: Implement.** Take the lock with `order.begin`, call `shown` on that transaction, then `judge` with `held.superseded(...)`. `ProgressWrite::commit` keeps the larger of the recorded and the new arrival. `Landed` and `Refuse` drop the transaction and record no arrival.
- [ ] **Step 4: Run again**, with `cargo test -p taiyaku-serve --lib document::`. Expected: PASS.
- [ ] **Step 5: Commit** `Check a position save under the write lock`

### Task 4: The route

**Files:**
- Modify: `crates/taiyaku-serve/src/progress.rs` (`load`, `store`, `Body`), `crates/taiyaku-serve/src/routes.rs` (`get_progress`, `put_progress`)
- Test: `crates/taiyaku-serve/src/progress/tests.rs`, `routes/tests.rs`; the calls of `progress::store` in `auth/tests.rs` (one) and `routes/tests.rs` (three) for its new parameter

**Interfaces:**
- Consumes: `put_checked_progress`, `Put`, `Checked`, `SaveId`, `Knew`.
- Produces: `progress::sent_in(conn: &Connection, work_id: i64, user_id: i64, view: &View, account: &Access) -> Result<Vec<Position>, String>`, which is `load` with an account plus the `retain_mut` narrowing now in `get_progress`. `get_progress` and the check both use it. `store` gains `save: Option<&SaveId>`. `Body` gains `save: Option<SaveId>` and `knew: Option<Knew>`.

- [ ] **Step 1: Write the failing tests**
  - `the_contracts_bodies_are_read_and_sent` in `progress/tests.rs`: `wire`'s `PUT` parses as `Body`; its positions survive `Position` and back unchanged.
  - `a_null_or_malformed_save_or_knew_is_refused`: `null`, `""`, 65 characters, 65 ids and a list where the object belongs, each for the key it fits: 422, and no row is stored.
  - `a_save_that_knew_the_position_is_stored_under_its_id`: `PUT` without keys, `GET`, `PUT` with `save: "p1"` and the id read; 204, and `GET` answers `"save": "p1"`.
  - `a_save_that_did_not_know_is_answered_with_the_position`: 409, `application/json`, the body equal to the next `GET`'s; the row unchanged. Then a save listing exactly the answer's ids: 204.
  - `a_save_after_a_clear_is_answered_with_no_positions`: marked unread through `POST /api/library/marks`, in `library_api/tests.rs` if only its fixture lists the work; 409 and `{"positions":[]}`; then `knew: {}`: 204.
  - `an_unknown_finish_in_another_edition_refuses_a_turn`: over HTTP, with real end evidence.
  - `a_hidden_position_neither_refuses_nor_shows` in module `narrowing`: `Reader::MangaOnly` at full slot 9, which `GET` leaves out. `knew: {}` is stored with 204. With a second, visible unknown position, the 409 lists that one alone.
  - `a_turn_on_its_own_lost_page_takes_the_check`: as `a_position_naming_its_own_lost_page_is_left_as_it_is`. With the id known: 204, the same slot and page, and `GET` answers the new id. Unknown: 409.
  - `of_two_saves_that_knew_the_same_position_one_is_refused` in module `a_save_waiting_for_the_write_lock`, after `of_two_corrections_from_one_tag_the_second_to_the_lock_is_refused`: statuses 204 and 409, and the stored id is the 204's.
  - `a_save_that_sends_no_list_is_not_checked`: `save` alone over another device's place: 204, stored under that id.
- [ ] **Step 2: Run** `cargo test -p taiyaku-serve --lib progress:: routes::tests::`. Expected: the new tests fail.
- [ ] **Step 3: Implement.** `deserialize_with` on both keys, so that a `null` is read as a value and refused. With `knew`, `Placed::Slot` becomes `Put::Place` and `Placed::Kept` becomes `Put::SamePage`; without it, both stay as they are. `shown` must read through the transaction it is given: `Library::read` answers from another connection, which can be behind the lock or wait for it. `Checked::Refused(positions)` answers `(StatusCode::CONFLICT, Json({"positions": positions}))`.
- [ ] **Step 4: Run again**, then `cargo test -p taiyaku-serve --lib auth:: document:: library_api::`. Expected: PASS.
- [ ] **Step 5: By hand,** read the positions outside the transaction, skip the narrowing in `shown`, and let `knew: null` through, one at a time. The two-saves, the hidden-position and the malformed test must fail. Restore.
- [ ] **Step 6: Commit** `Refuse a position save that did not know the stored one`

### Task 5: A real library, the notes and the gate

**Files:** `docs/notes.md` (a new section at the end), `docs/status.md` (the Rust test count, in both places), `docs/contracts/README.md` if Task 4 changed who loads what.

- [ ] **Step 1: Run the branch against a copy of a real library,** scans off. Check with `curl` as two sign-ins of one account: the upgrade gives every position an id; a checked save lands; one that did not know is refused; mark as unread, then a refusal with no positions; a `PUT` from the published web build still answers 204.
- [ ] **Step 2: Time it.** 200 `PUT`s on a volume with positions in several editions, with and without `knew`: the check reads layouts while it holds the write lock. Record median and slowest. If the slowest adds more than 50 ms, stop and report before going on.
- [ ] **Step 3: Write the notes section:** what is refused and why 409, the measurement, what was checked on the copy and what was not. Cite the spec; repeat none of it.
- [ ] **Step 4: Run** `cargo fmt --check`, `cargo clippy --workspace --all-targets --all-features -- -D warnings`, `node scripts/check-comments.mjs`, `git diff --check` and `scripts/check-all.sh --no-web --no-wasm`. Send the gate's output to a log and quote its last line. Where Rust tests fail that also fail on `origin/main` on this machine, compare the two lists of names; CI settles the rest.
- [ ] **Step 5: Update the test count** by the number of tests added, and let CI's count check confirm it. No open item is opened or closed: the gaps go in with the iOS PR.
- [ ] **Step 6: Commit** `Record the checked saves' measurements`, then have the full `origin/main...HEAD` diff reviewed and report the findings to davey before any push or PR.
