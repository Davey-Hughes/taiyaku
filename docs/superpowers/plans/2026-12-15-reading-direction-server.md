# Reading direction sync server implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give each Taiyaku account independently writable defaults and exceptions that converge across devices.

**Architecture:** A small SQLite store records the latest choice per target and tracks retries separately. One account resource presents only visible preferences. The [iOS plan](2026-12-15-reading-direction-ios.md) consumes the same JSON examples.

**Tech Stack:** Rust, rusqlite, Axum, serde, Cargo.

**Spec:** [Reading direction by library and series](../specs/2026-12-15-ios-reading-direction-design.md)

## Global Constraints

- GET and PUT `/api/me/reading-direction` only. No metadata, web or progress changes.
- Use an append-only migration. Scope by the requesting account, never by a client-supplied owner.
- Last accepted edit wins per target. A clear is a revision. Never compare device clocks.
- Before trusting a new test, hand-apply the defect, observe failure and restore. Commit only the task's files on green.

## Review Focus

- A retry after another device's reset cannot resurrect an override (S1).
- A racing seed cannot replace an intentional clear (S1).
- Deleting a library cannot delete a series preference that another library still uses (S1).
- A series visible through just one of two libraries stays available without exposing the hidden library (S2).
- Omitting the direction field cannot silently clear it (S2).

## Wire contract for both plans

Create `docs/contracts/reading-direction.json` with `snapshot`, `writes` and `invalid` cases in S2.
GET returns `{"user_id":7,"entries":[{"target":{"kind":"series","id":42},"direction":"rtl","revision":1}]}`.
Other targets: `{"kind":"global"}`, `{"kind":"library","id":3}`, `{"kind":"work","slug":"one-shot"}`.
Include visible clears with `"direction":null`; absence means never set or no longer visible.
PUT one `{"target":{"kind":"series","id":42},"direction":null,"seed":false,"writer":"7e3c4438-6cb3-45be-93fa-7717bbdd405d","sequence":2}`.
Require all fields. Only `rtl` or `ltr` for a seed or global; explicit null clears other targets.
Return 204 on acceptance, ignored seed or duplicate. A target miss is 404, distinct from an unsupported GET.

One writer UUID per durable client queue, one outstanding request per writer. Allocate positive signed 64-bit sequence numbers **at dispatch** and persist the exact request before sending. Inside the write transaction, ignore sequences at or below this writer's high-water mark; advance the mark even for a losing seed. A fresh edit always gets a new sequence. This bounds retry state by writer count, not edit count. Never reuse a writer after losing its counter. GET after draining supplies canonical values and per-target revisions.

## File map and sequence

S1 owns the library migration and atomic store. S2 owns the HTTP boundary, visibility rules, shared examples and documentation. Paths are relative to the repository root.

### Task S1. Store independently versioned choices

**Files:** Add `crates/taiyaku-library/src/schema/047_reading_direction.sql`, `crates/taiyaku-library/src/reading_direction.rs` and `crates/taiyaku-library/src/reading_direction/tests.rs`. Update `crates/taiyaku-library/src/{schema,lib}.rs` at the migration array, version and module declarations.

**Interfaces:** Export `Target::{Global,Library(i64),Series(i64),Work(i64)}`, `Direction::{Rtl,Ltr}`, `Entry { target: Target, direction: Option<Direction>, revision: i64 }` and `Write { target: Target, direction: Option<Direction>, seed: bool, writer: String, sequence: i64 }`. These use internal IDs; only S2 deals with slugs.

- [ ] Add `reading_direction::tests` cases: `upgrade_46_and_reopen` preserves existing accounts and choices after reopen; `retry_after_clear` writes A1 RTL, B1 clear, A1 retry and asserts `direction == None`, `revision == 2`. `first_seed_wins` races two device seeds, asserts one global at revision 1, then tries a seed over a series clear and asserts still cleared. `deletion_is_scoped` removes one library, then series, work and user, checking only the intended rows and writer state disappear. Include same numeric ID in different target kinds and independently advancing writes.
- [ ] Run `cargo test -p taiyaku-library reading_direction`; confirm missing store or migration.
- [ ] Append 047 and register version 47. Use separate global/library/series/work tables with primary key `(user_id, target_id)` (global: user only), cascading foreign keys to `user`, `library`, `series`, `work`, positive revisions and constrained direction text. Keep null exception rows. Add a cascading `(user_id, writer)` high-water table. Check existing schema-version tests.
- [ ] Implement `reading_direction::entries(conn: &Connection, user_id: i64) -> rusqlite::Result<Vec<Entry>>` and `apply(tx: &Transaction<'_>, user_id: i64, write: &Write) -> rusqlite::Result<()>`. Read only this user's rows. Apply the wire sequencing rule in the caller's transaction; insert-only for seed, else upsert and increment even on clear. Never infer seed eligibility from the direction value.
- [ ] Run `cargo test -p taiyaku-library`; expect green including schema upgrade and cascades. Commit `Store account reading directions with retry-safe writes`.

### Task S2. Serve the current account's visible choices

**Files:** Create `crates/taiyaku-serve/src/reading_direction.rs` and `crates/taiyaku-serve/src/reading_direction/tests.rs`. Modify `crates/taiyaku-serve/src/{lib,routes}.rs` at `guarded_routes`, grant and narrowing inventories, and `crates/taiyaku-serve/src/auth/tests.rs`. Reuse `crates/taiyaku-library/src/{account,browse}.rs` visibility queries, extracting shared predicates there if needed. Add `docs/contracts/reading-direction.json`; update `docs/contracts/README.md` and `docs/guide/server.md`.

**Interfaces:** Consume S1 and expose GET/PUT per the contract. `reading_direction::get` and `put` follow the existing `/api/me` handler extractor pattern; execute database work on the library blocking pool with `Principal.user_id` and `Principal.access`.

- [ ] Write contract cases and load via `include_str!`. `direction_round_trip` uses `Router::oneshot` and `test_support` fixtures to assert every target, revision, null clear and 204, including two accounts on the same work and independent edits across devices. `direction_invalid` rejects missing direction, invalid enum, extra owner, local keys, malformed ID, zero sequence and null global/seed (4xx; snapshot unchanged).
- [ ] Test `direction_visibility`: anonymous refused, same key isolated by user, hidden and nonexistent PUT both 404, GET omits hidden rows after revocation. Exercise a shared series with only one grant, missing works, filed versus unfiled slugs, scanned and hand-imported standalones. Assert no `work.reading` or progress change. Cover both methods in the route inventories, with a typed PUT grant proof.
- [ ] Run `cargo test -p taiyaku-serve reading_direction`; expect missing route or contract failure.
- [ ] Register GET and PUT beside `/api/me`. Strictly decode typed targets and a required nullable direction, rejecting unknown fields. Authorize against full grants: require an existing granted library, a series with a visible nonmissing member work, or a visible nonmissing unfiled work. Use browse-equivalent edition visibility; translate slug ↔ ID. Check PUT visibility in S1's write transaction; filter GET before serialization. Inherit private/no-store behavior. Record `RefusesAndFilters` and `NoPages` in the ordered inventories and update tested counts.
- [ ] Document coverage and API semantics, including reset, retry, unsupported servers and per-account defaults. Run `cargo test -p taiyaku-library -p taiyaku-serve`; require all tests including inventories green. Commit `Expose visible reading directions for the current account`.

Before push run `scripts/check-all.sh` into a scratch log, checking exit status and quoting its final line. With the iOS changes on this branch, run once after I5. Exercise the API with a real library before merge.
