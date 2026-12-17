# Custom cover follow-up implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Protect originals and reader capacity, and keep overrides editable on the right target.

**Architecture:** Use the existing SQLite writer and generation queue. Align the fold guard and volume panel with artwork ownership.

**Tech Stack:** Rust, rusqlite, Tokio, nextest, React and Vitest.

**Spec:** [Custom cover follow-up](../specs/2026-12-15-custom-cover-follow-up-design.md)

## Global Constraints

Keep migration 047, the API, grant rules, 16 MiB limit and database-specific directories. Reproduce both Rust failures on the unmodified implementation before fixing either. Use nextest isolation.

## Review Focus

- Last reference cleared while a second handle reuses the file: no missing original.
- Fresh reference between GC query and unlink: mutually exclusive writers.
- Cold fitting AVIF: both reader priorities queue; cheap fits still bypass.
- Last chapter absorbed: neither scope replaces volume artwork.
- Sole remaining override: reset must reach the edition, then return to work.

### Task 1: Serialize publication and collection

**Files:** `crates/taiyaku-serve/src/custom_covers.rs`, `custom_covers/tests.rs`; `crates/taiyaku-library/src/custom_cover.rs`, `custom_cover/tests.rs`.
**Interfaces:** Keep `gc_if_unreferenced(&Connection, &Path, &str) -> Result<bool, String>` and the HTTP handlers.

- [ ] With independent opens of one file, force a clear before PUT's first writer transaction and contend during GC's reference query. Check committed bytes and exclusion, not elapsed time.
- [ ] Run `cargo nextest run --workspace --all-features custom_cover`; expect lost bytes and an interleaving writer. Capture Task 2's failure too.
- [ ] Lock before target recheck and file reuse. Commit before GC; lock GC separately through unlink. Keep the permit wait outside transactions.
- [ ] Repeat the selection; expect all pass. Commit the writer fix and tests.

### Task 2: Bound AVIF reader probes

**Files:** `crates/taiyaku-serve/src/cover.rs`, `cover/tests.rs`.
**Interfaces:** Preserve `cached_or_generated_page` and `Fitted::Original`.

- [ ] Hold every permit and request a cold 16×16 AVIF at edge 16 for Active and Prefetch. Observe queue entry versus early completion, release, and compare original bytes.
- [ ] Run `cargo nextest run -p taiyaku-serve --features avif-dav1d avif`; expect premature completion.
- [ ] Defer AVIF dimensions to the permitted worker with cache recheck. Retain the permit through any resize.
- [ ] Run `cargo nextest run -p taiyaku-serve --features avif-dav1d cover::` and the default-feature counterpart; expect green, including cheap fits. Commit.

### Task 3: Keep chapter artwork off volumes

**Files:** `crates/taiyaku-library/src/fold.rs`, `fold/tests.rs`, `derive/placement/tests.rs`.
**Interfaces:** Preserve `absorb` and `move_edition` results.

- [ ] Exercise the last-chapter fixture with both override scopes. Check moved edition, source work and destination work separately in the partial move fixture; hand-mutate the latter to prove detection.
- [ ] Run `cargo nextest run -p taiyaku-library last_chapter custom_cover`; expect unwanted artwork on the volume.
- [ ] Guard both carries with the entry-to-volume exception. Preserve ordinary merge and partial move behavior.
- [ ] Repeat the selection; expect green. Commit.

### Task 4: Expose the last override and ship the notice

**Files:** `web/src/{VolumePanel,Licence}.tsx`, `web/src/licenceTexts.ts`, `web/src/licences/dav1d-COPYING.txt`, `web/tests/{VolumePanel,Licence}.test.tsx`, `README.md`.
**Interfaces:** Existing edition DELETE and licence text loader.

- [ ] Test a lone override, its edition DELETE and subsequent work-only controls. Extend licence order and full-text assertions.
- [ ] Run `pnpm -C web test:jsdom VolumePanel Licence`; expect missing target and notice.
- [ ] Show the selector for multiple editions or a sole override, clearing stale selection after reset. Mirror libarchive for dav1d's upstream COPYING and README.
- [ ] Repeat the selection and run `pnpm -C web test:browser Licence`; expect green. Commit scoped changes.

### Task 5: Verify integration

**Files:** `docs/status.md` Rust totals and web breakdown.
**Interfaces:** All preceding tasks; no new API.

- [ ] Measure both suites, update totals, run `scripts/check-all.sh` with the real corpus and verify JUnit via `scripts/status-test-count.mjs`. Expect all green.
- [ ] Check replacement, reset, OPDS, reload, rescan and sibling isolation on a disposable real-library copy. Commit the counts and review the complete branch against `origin/main`. Keep publication local.
