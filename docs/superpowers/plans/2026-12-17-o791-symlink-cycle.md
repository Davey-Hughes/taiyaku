# O791 Explicit Symlink Cycle Detection Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep `MAX_DEPTH = 32` and add explicit ancestor-stack cycle detection plus `ELOOP` propagation to both `taiyaku-cli`'s inventory walker and `taiyaku-library`'s scanner walker, closing O791.

**Architecture:** Each walker resolves directory identity via `(dev, ino)` from `std::fs::metadata` on Unix (canonical path on non-Unix) and carries an active ancestor stack (`Vec<(DirId, PathBuf)>`) pushed before recursing into children and popped afterward. Child entries use `std::fs::metadata` instead of `Path::is_dir()` so `ErrorKind::FilesystemLoop` (`ELOOP`) surfaces as a hard symlink-cycle error instead of silently returning `false`.

**Tech Stack:** Rust (edition 2024, MSRV 1.92), `std::fs::metadata`, `std::os::unix::fs::MetadataExt`, `std::io::ErrorKind::FilesystemLoop`.

**Spec:** `docs/superpowers/specs/2026-12-17-o791-symlink-cycle-design.md`

## Global Constraints

- `unsafe_code = "forbid"`; no new dependencies; MSRV 1.92; edition 2024.
- Pedantic Clippy (`-D warnings`), `cargo fmt`, and `node scripts/check-comments.mjs` must pass.
- Say "directory", never "folder", in docs, comments, and new code.
- Comments state why (no history markers); keep doc comments concise within the comment guard's budget.
- Keep `MAX_DEPTH: u32 = 32` in both `inventory.rs` and `scan.rs`.
- Hand-apply the defect each new test guards against and watch it fail before trusting the test.

## Review Focus

1. **Direct symlink-to-symlink loop (`a -> b`, `b -> a`)** — `metadata` returns `ErrorKind::FilesystemLoop`; must fail with `"symlink cycle"` instead of being silently skipped via `is_dir() == false` (pinned in Tasks 1 and 2).
2. **Two-link cycle beneath 11 real directories (`d01/.../d11/loop -> .hop -> .`)** — hits `ELOOP` before depth 32 on old code even without mount-namespace churn; must fail with `"symlink cycle"` on first revisit (pinned in Tasks 1 and 2).
3. **Non-cyclic sibling/DAG symlink (`a/link -> ../b`)** — ancestor stack must pop on return so sibling symlinks still walk cleanly and count their contents (pinned in Tasks 1 and 2).
4. **Dangling symlink (`broken -> missing`)** — `metadata` returns `NotFound`; must not error as a cycle and must preserve existing walk behavior (pinned in Tasks 1 and 2).
5. **Unreadable sibling directory in `scan.rs`** — `read_dir` failure returns `MeasureError::Unreadable` which the parent catches and continues; `ancestors` must not leak an un-popped ID if `read_dir` fails, and a later symlink to an unreadable directory or sibling must not falsely trigger a cycle (verified by pushing onto `ancestors` only after `read_dir` succeeds, and popping right after the child loop; covered by existing unreadable-dir tests plus Task 2).

---

### Task 1: Cycle detection and `ELOOP` propagation in `taiyaku-cli` inventory walker

**Files:**
- Modify: `crates/taiyaku-cli/src/inventory.rs:128-196`
- Test: `crates/taiyaku-cli/src/inventory/tests.rs:152-220`

**Interfaces:**
- Consumes: `std::fs::metadata`, `std::io::ErrorKind::FilesystemLoop`, `std::os::unix::fs::MetadataExt` (Unix), `std::fs::canonicalize` (non-Unix).
- Produces: private `DirId`, `dir_id(path: &Path) -> Result<DirId, std::io::Error>`, updated `totals` and `totals_at(dir: &Path, depth: u32, ancestors: &mut Vec<(DirId, PathBuf)>, walked: &mut Walked) -> Result<Totals, String>`.

- [ ] **Step 1: Write failing tests in `crates/taiyaku-cli/src/inventory/tests.rs`**

Update `a_symlink_cycle_errors_naming_the_depth_instead_of_a_truncated_ok` (rename to `a_symlink_cycle_errors_naming_the_cycle_instead_of_a_truncated_ok`) to assert `error.contains("symlink cycle")` and `walked.dirs == 1` (proves first-revisit detection, not depth 32). Keep `a_directory_nested_exactly_to_the_limit_is_walked_rather_than_refused` and `a_directory_nested_past_the_limit_errors_naming_the_depth` asserting `MAX_DEPTH` (`32`).

Add four `#[cfg(unix)]` tests in `crates/taiyaku-cli/src/inventory/tests.rs`:
1. `a_two_link_cycle_beneath_real_directories_errors_naming_the_cycle`: creates `d01/..d11`, `.hop -> .`, `loop -> .hop`, asserts `totals(&root, &mut walked)` returns `Err` containing `"symlink cycle"`.
2. `a_direct_symlink_loop_errors_naming_the_cycle`: creates `a -> b` and `b -> a` inside `root`, asserts `totals(&root, &mut walked)` returns `Err` containing `"symlink cycle"`.
3. `a_non_cyclic_sibling_symlink_is_walked_without_cycle_error`: creates `a/000.jpg`, `b/link -> ../a`, asserts `totals(&root, &mut walked)` returns `Ok` with `measured.pages == 2` (1 in `a`, 1 via `b/link`).
4. `a_dangling_symlink_does_not_error_as_a_cycle`: creates `broken -> missing` and `000.jpg`, asserts `totals(&root, &mut walked)` returns `Ok` with `measured.pages == 1`.

- [ ] **Step 2: Run inventory tests to verify RED**

Run: `cargo test -p taiyaku-cli --lib inventory::tests`
Expected: FAIL on the renamed cycle test (`walked.dirs` is 33 and message names depth, not `"symlink cycle"`), FAIL on the two-link cycle test (`Ok` truncated or `ELOOP`), FAIL on the direct symlink loop test (`Ok` because `is_dir()` swallowed `ELOOP`).

- [ ] **Step 3: Implement cycle detection in `crates/taiyaku-cli/src/inventory.rs`**

1. Keep `const MAX_DEPTH: u32 = 32;` and update its doc comment to explain that `MAX_DEPTH` bounds non-cyclic directory depth while the ancestor stack catches symlink cycles at their first revisit (citing O791, concise, no history markers).
2. Add private `DirId` (`#[cfg(unix)] struct DirId(u64, u64)` with `#[derive(Clone, Copy, PartialEq, Eq)]`; `#[cfg(not(unix))] struct DirId(PathBuf)` with `#[derive(Clone, PartialEq, Eq)]`) and `fn dir_id(path: &Path) -> Result<DirId, std::io::Error>` using `std::fs::metadata(path)` + `(meta.dev(), meta.ino())` on Unix and `std::fs::canonicalize(path)` on non-Unix.
3. Update `totals` to initialize `let mut ancestors = Vec::new();` and call `totals_at(dir, 0, &mut ancestors, walked)`.
4. In `totals_at`:
   - Check `depth > MAX_DEPTH` -> `Err(format!("{}: nested past {MAX_DEPTH} directories deep", dir.display()))`.
   - Call `dir_id(dir)`: map `ErrorKind::FilesystemLoop` to `format!("{}: symlink cycle", dir.display())`, other errors to `format!("{}: {e}", dir.display())`.
   - If `let Some((_, ancestor)) = ancestors.iter().find(|(seen, _)| *seen == id)` -> return `Err(format!("{}: symlink cycle back to {}", dir.display(), ancestor.display()))`.
   - Increment `walked.dirs`, call `read_dir(dir)`.
   - For each non-dot entry, match `std::fs::metadata(&path)`:
     - `Ok(meta) if meta.is_dir()` -> `child_paths.push(path)`
     - `Err(e) if e.kind() == std::io::ErrorKind::FilesystemLoop` -> return `Err(format!("{}: symlink cycle", path.display()))`
     - `_` -> `if taiyaku_read::is_page_name(&name) { here += 1; }`
   - Push `(id, dir.to_path_buf())` to `ancestors`, recurse over `child_paths`, pop from `ancestors` before returning `Ok`.

- [ ] **Step 4: Run `taiyaku-cli` tests to verify GREEN**

Run: `cargo test -p taiyaku-cli --lib inventory::tests`
Expected: PASS (all inventory tests green, 0 warnings).

- [ ] **Step 5: Hand-mutate and verify each new test catches its defect**

Temporarily verify (and restore):
- Dropping the `ancestors.iter().find(...)` check breaks the cycle and two-link-cycle tests.
- Dropping the `FilesystemLoop` arm breaks `a_direct_symlink_loop_errors_naming_the_cycle`.
- Dropping `ancestors.pop()` breaks `a_non_cyclic_sibling_symlink_is_walked_without_cycle_error`.

- [ ] **Step 6: Commit Task 1**

```bash
git add crates/taiyaku-cli/src/inventory.rs crates/taiyaku-cli/src/inventory/tests.rs
git commit -m "Detect symlink cycles directly in inventory walk"
```

---

### Task 2: Cycle detection and `ELOOP` propagation in `taiyaku-library` scanner walker

**Files:**
- Modify: `crates/taiyaku-library/src/scan.rs:2680-2698, 4568-4865`
- Test: `crates/taiyaku-library/src/scan/tests.rs:450-500`

**Interfaces:**
- Consumes: same `std::fs::metadata` / `MetadataExt` / `FilesystemLoop` pattern as Task 1.
- Produces: `MeasureError::Cycle(String)`, private `DirId` and `dir_metadata_and_id(path: &Path) -> Result<(std::fs::Metadata, DirId), std::io::Error>`, updated `measure_dir` taking `ancestors: &mut Vec<(DirId, PathBuf)>`.

- [ ] **Step 1: Write failing tests in `crates/taiyaku-library/src/scan/tests.rs`**

Update `a_symlink_cycle_is_an_error_naming_the_depth_rather_than_a_silent_truncation` (rename to `a_symlink_cycle_is_an_error_naming_the_cycle_rather_than_a_silent_truncation`) to assert `message.contains("symlink cycle")`. Keep `a_failed_scan_records_failed_rather_than_ok_or_nothing` unchanged (it still expects `Err` and `last_scan_status == Some("failed")`).

Add five tests in `crates/taiyaku-library/src/scan/tests.rs`:
1. `a_two_link_cycle_beneath_real_directories_fails_the_scan_naming_the_cycle` (`#[cfg(unix)]`): creates `d01/..d11`, `.hop -> .`, `loop -> .hop`; asserts `scan_root` returns `Err` containing `"symlink cycle"` and `last_scan_status == Some("failed")`.
2. `a_direct_symlink_loop_fails_the_scan_naming_the_cycle` (`#[cfg(unix)]`): creates `a -> b`, `b -> a` inside root; asserts `scan_root` returns `Err` containing `"symlink cycle"` and `last_scan_status == Some("failed")`.
3. `a_non_cyclic_sibling_symlink_scans_without_cycle_error` (`#[cfg(unix)]`): creates `a/000.jpg` and `b/link -> ../a`; asserts `scan_root` returns `Ok` with `report.dirs >= 3`.
4. `a_dangling_symlink_does_not_fail_the_scan_as_a_cycle` (`#[cfg(unix)]`): creates `broken -> missing` and `vol/000.jpg`; asserts `scan_root` returns `Ok`.
5. `a_scan_walks_a_real_tree_at_the_limit_and_refuses_it_one_level_deeper`: creates 32 nested directories (`MAX_DEPTH`), asserts `scan_root` succeeds with `report.dirs == 33`; adds one more directory (level 33), asserts `scan_root` fails with `"nested past 32 directories deep"` and `last_scan_status == Some("failed")`.

- [ ] **Step 2: Run scoped scan tests to verify RED**

Run: `cargo test -p taiyaku-library --lib scan::tests::a_symlink_cycle scan::tests::a_two_link_cycle scan::tests::a_direct_symlink_loop scan::tests::a_non_cyclic_sibling scan::tests::a_dangling_symlink scan::tests::a_scan_walks_a_real_tree`
Expected: FAIL on the renamed cycle test, two-link cycle test, and direct symlink loop test.

- [ ] **Step 3: Implement cycle detection in `crates/taiyaku-library/src/scan.rs`**

1. Keep `const MAX_DEPTH: u32 = 32;` and update doc comments on `scan_root`, `MAX_DEPTH`, `MeasureError`, and `measure` to reflect explicit cycle detection alongside `MAX_DEPTH` (concise, no history markers).
2. Add `MeasureError::Cycle(String)` and include it in `MeasureError::into_message` and the propagation match in `measure_dir` (`Err(err @ (MeasureError::TooDeep(_) | MeasureError::Cycle(_))) => return Err(err)`).
3. Add private `DirId` and `fn dir_metadata_and_id(path: &Path) -> Result<(std::fs::Metadata, DirId), std::io::Error>` (Unix `(meta.dev(), meta.ino())`, non-Unix `std::fs::canonicalize(path)?`).
4. Update `measure` to create `let mut ancestors = Vec::new();` and pass `&mut ancestors` to `measure_dir`.
5. In `measure_dir`:
   - Check `depth > MAX_DEPTH` -> `Err(MeasureError::TooDeep(format!("{}: nested past {MAX_DEPTH} directories deep", path.display())))`.
   - Call `dir_metadata_and_id(path)`: map `ErrorKind::FilesystemLoop` to `MeasureError::Cycle(format!("{}: symlink cycle", path.display()))`, other errors to `MeasureError::Unreadable(format!("{}: {e}", path.display()))`.
   - Check `if let Some((_, ancestor)) = ancestors.iter().find(|(seen, _)| *seen == id)` -> return `Err(MeasureError::Cycle(format!("{}: symlink cycle back to {}", path.display(), ancestor.display())))`.
   - Call `read_dir(path)` (before pushing onto `ancestors`, so an `Unreadable` return never leaves a stale entry in `ancestors`).
   - For each non-dot child entry, replace `let is_dir = child_path.is_dir();` with:
     - `Ok(child_meta) => child_meta.is_dir()`
     - `Err(e) if e.kind() == std::io::ErrorKind::FilesystemLoop => return Err(MeasureError::Cycle(format!("{}: symlink cycle", child_path.display())))`
     - `Err(_) => false`
   - Keep `excluder`, `nested`, `entry_count`, and sorting unchanged.
   - Push `(id, path.to_path_buf())` to `ancestors`, run the `dir_entries` recursion loop, pop from `ancestors` right after the loop.

- [ ] **Step 4: Run `taiyaku-library` scan tests to verify GREEN**

Run: `cargo test -p taiyaku-library --lib scan::tests`
Expected: PASS (all scan tests green, 0 warnings).

- [ ] **Step 5: Hand-mutate and verify each new test catches its defect**

Temporarily verify (and restore):
- Dropping the `ancestors.iter().find(...)` check breaks the cycle and two-link-cycle tests.
- Dropping the `FilesystemLoop` arm breaks `a_direct_symlink_loop_fails_the_scan_naming_the_cycle`.
- Dropping `ancestors.pop()` breaks `a_non_cyclic_sibling_symlink_scans_without_cycle_error`.
- Changing `depth > MAX_DEPTH` to `depth >= MAX_DEPTH` breaks `a_scan_walks_a_real_tree_at_the_limit_and_refuses_it_one_level_deeper`.

- [ ] **Step 6: Commit Task 2**

```bash
git add crates/taiyaku-library/src/scan.rs crates/taiyaku-library/src/scan/tests.rs
git commit -m "Detect symlink cycles directly in library scan walk"
```

---

### Task 3: Close O791 in `docs/status.md`, run full gate, and run whole-branch review

**Files:**
- Modify: `docs/status.md` (Rust test counts at lines 205 & 296, closed-list sentence at line 1584, O791 row at line 2301, open count at line 9754)

**Interfaces:**
- Consumes: exact all-features Rust test count from `scripts/check-all.sh` / `status-test-count.mjs`.
- Produces: updated `docs/status.md` closing O791 (425 closed, 273 open; O791 added to the closed list), clean `scripts/check-all.sh` verdict, whole-branch review findings.

- [ ] **Step 1: Update `docs/status.md` to close O791**

1. Mark O791 `[x]` and rewrite its row to state what was done (both `inventory::totals_at` and `scan::measure_dir` keep `MAX_DEPTH = 32`, track active ancestors via `(dev, ino)` on Unix / canonical path on non-Unix, and propagate `ErrorKind::FilesystemLoop` as a hard symlink-cycle error; name the tests and what remains, e.g., `taiyaku-read`'s `directory_walk` is separate and unchanged).
2. Add `O791` in numerical order to the "are now closed" list at line 1584; update "Four hundred and twenty-four" -> "Four hundred and twenty-five" and "leaving two hundred and seventy-four" -> "leaving two hundred and seventy-three".
3. Update "What remains: the two hundred and seventy-four open items" -> "two hundred and seventy-three" at line 9754.
4. Update the Rust all-features test count at lines 205 and 296 (+9 new tests: 6914 -> 6923, verified against `node scripts/status-test-count.mjs` after running nextest).

- [ ] **Step 2: Run quick checks (`fmt`, `clippy`, `check-comments`, `diff --check`)**

Run:
- `cargo fmt --all -- --check`
- `cargo clippy --workspace --all-targets --all-features -- -D warnings`
- `cargo clippy --workspace --all-targets -- -D warnings`
- `node scripts/check-comments.mjs`
- `git diff --check origin/main...HEAD`
Expected: all exit 0.

- [ ] **Step 3: Commit Task 3 (plus design/plan docs)**

Commit `docs/status.md`, `docs/superpowers/specs/2026-12-17-o791-symlink-cycle-design.md`, and `docs/superpowers/plans/2026-12-17-o791-symlink-cycle.md`.

- [ ] **Step 4: Run full local gate (`scripts/check-all.sh`) and whole-branch review**

1. Ensure `web/node_modules` is copied (not symlinked) into the worktree so the web and browser stages are measured.
2. Run `scripts/check-all.sh` logging to `/home/davey/.local/state/agents/taiyaku/o791-symlink-cycle/scratch/gate1/check-all.log` (never piped), record exit code and quote its last line.
3. Dispatch an independent review subagent on `origin/main..HEAD` to review the entire branch diff and verify every claim in `docs/status.md` against the code and measurements.
4. Fix any review findings, re-verify, and report findings to Davey before opening the PR.
