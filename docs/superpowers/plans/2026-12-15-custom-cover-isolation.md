# Custom cover isolation implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prevent cross-database deletion and bound concurrent upload decodes.

**Architecture:** Derive a sibling directory from the complete database name.
Queue validation on the shared background lane between lookup and mutation.

**Tech Stack:** Rust, rusqlite, Tokio, Axum, nextest.

**Spec:** [Custom cover isolation](../specs/2026-12-15-custom-cover-isolation-design.md)

## Global Constraints

Keep the schema, route responses, per-database deduplication and `16 MiB`
upload limit. No lock across the permit wait. Never delete a shared store.

## Review Focus

- Same stem with different extensions: distinct stores (1).
- Non-UTF-8 names: preserve the full native name (1).
- Identical bytes across databases: clear only one copy (1).
- Saturation: an upload cannot bypass the generation queue (2).
- Missing target or invalid upload: preserve refusal and free capacity (2).

### Task 1: Isolate originals

**Files:** `crates/taiyaku-library/src/custom_cover.rs`, its `custom_cover/tests.rs`,
`docs/guide/backups.md`. **Interface:** `directory_for(&Path) -> PathBuf`.

- [ ] In `gc_preserves_a_sibling_databases_identical_cover`, open `library.db`
  and `library.sqlite` in one temporary directory, assign the same bytes to
  a series in each, clear the first and run GC. Assert its file is gone and
  the second still reads the original bytes. Update the existing directory
  assertions for `library.db.custom-covers` and a Unix non-UTF-8 name.
- [ ] Run `cargo nextest run -p taiyaku-library custom_cover`; witness shared-file loss.
- [ ] Append `.custom-covers` without replacing the extension. Document matching
  snapshots, restore renames and copying from the unpublished layout.
- [ ] Rerun the selection; verify isolation and within-library deduplication pass.
- [ ] Commit the storage fix and guide.

### Task 2: Bound validation

**Files:** `crates/taiyaku-serve/src/custom_covers.rs`, its `custom_covers/tests.rs`.
**Interface:** `put_target_cover` keeps its arguments and response.

- [ ] In `upload_waits_for_a_generation_permit`, use `HeldPermits::every()`
  and an authenticated PUT to a real target with a corrupt image. Check that
  the handler queues before returning the decode error. A missing target must
  still return 404 while held. Release one slot, check 400 and that a valid
  PUT can reuse the slot. Bound waits and release guards before assertions.
- [ ] Run `cargo nextest run -p taiyaku-serve upload_waits_for_a_generation_permit`;
  witness premature completion.
- [ ] Perform the first lookup on a blocking worker. Await
  `cover::GENERATION_LIMIT.acquire(crate::limit::Priority::Background)` and
  move the guard into the blocking worker that validates the image. Drop it
  before acquiring the write lock and rechecking the target.
- [ ] Rerun `cargo nextest run -p taiyaku-serve custom_cover` with default
  features and with `--features avif-dav1d`; verify all pass.
- [ ] Commit the limiter fix and test.

### Verification

- [ ] Recount the Rust test delta and update both totals in `docs/status.md`.
- [ ] Run `cargo fmt --all -- --check`, `cargo nextest run --workspace`,
  `node scripts/check-comments.mjs --base origin/main` and `git diff --check`.
  Record any full-gate limitation and request review of the combined changes.
