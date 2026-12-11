# Lint warnings Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** the CI `lint` job prints no warnings: the doc step checks private items' docs and is quiet, and `clippy::pedantic` is clean on production code and blocking.

**Architecture:** three squash-merged PRs, each a mechanical change with no behaviour change. PR A (branch `lint-doc-links`) fixes the broken links in private items' docs and widens the doc step. PR B (`lint-pedantic-1`) makes taiyaku-library, taiyaku-cli and taiyaku-core production code pedantic-clean. PR C (`lint-pedantic-2`) does taiyaku-serve and taiyaku-read, then makes the pedantic step blocking.

**Tech Stack:** Rust 1.100.0 (rust-toolchain.toml), clippy, rustdoc; Forgejo CI (`.forgejo/workflows/ci.yml`), `scripts/check-all.sh`.

**Spec:** the owner's rulings below. Measured on main `6477e725` (#396): 907 unique pedantic sites, 226 of them in production code; the doc step with `--document-private-items` fails on 30 errors.

## Owner rulings (2026-12-10 PT)

1. Pedantic becomes **blocking**, not advisory.
2. Pedantic checks **production code only**: `--lib --bins`, not `--all-targets`. Tests keep the default lints in the blocking Clippy step.
3. `too_many_lines` is allowed workspace-wide (`-A clippy::too_many_lines` on the command line). `must_use_candidate` and the cast lints are fixed, the casts the way #45 did. Every other site is fixed, or carries a per-site `#[expect(clippy::<lint>, reason = "…")]` where the fix would read worse.
4. The doc step gains `--document-private-items` and `-A rustdoc::private_intra_doc_links`, after the broken links it then finds are fixed.

## Global Constraints

- **No behaviour change, and no rename beyond what a lint demands** (the coordinator's condition: print-fix PR 2 rebases over B and C). Never rename a serde field, an SQL column or alias, a route, a CLI flag or a JSON key. Where a lint asks for one of those, use `#[expect]`.
- **No Cargo.lock change**, and no `cargo update`. Every branch starts from a main at or after #397 (`1db4777b`, haiyaku 0.2.3).
- Comments say why (AGENTS.md). An `#[expect]` reason is one short clause saying why the lint's advice is wrong *here*. It carries no history and no measurement. `scripts/comment-budget.json` is not raised: shorten instead. The guard counts `.forgejo/` YAML comments too.
- `rust-version` is 1.91: a std API newer than that (a clippy suggestion such as `Duration::from_hours`) must pass the gate's "Check at the declared Rust version" step, or the site keeps its old form with an `#[expect]`.
- **Cast policy (#45, docs/ci.md "The pedantic lints…"):** truncation, sign loss or wrap becomes `T::try_from(x)`. Use `.expect("…")` only where the code proves the bound, argued once in a `# Panics` section or in a named helper. **A value read from a file, an archive, a request or the database gets a fallible path that returns the module's existing error, never `expect`.** No widen-then-clamp (`(x as u64).min(MAX) as u32`). `cast_precision_loss` is an `#[expect]` (no fallible int→float exists).
- `must_use_candidate` and `return_self_not_must_use` take `#[must_use]`. `unused_self` becomes an associated function (`Self::f`) unless a trait or a sibling-method pattern needs `self`; then `#[expect]`.
- A `format_push_string` rewrite uses `write!` the way the same crate already writes into a `String` (grep `write!(` in the crate first).
- Subagents run on `opus`. Each implementer uses its own worktree and `CARGO_TARGET_DIR`, and never `--amend`s.
- The gate: `env -u TAIYAKU_CORPUS NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| <scratch>/gate.log 2>&1; echo $? >| <scratch>/gate.exit`. Never pipe it. Quote its `all green` line. `web/node_modules` must be copied in, never symlinked.

**The pedantic worklist for one crate** (used by every B and C task):

```sh
env -u TAIYAKU_CORPUS cargo clippy -p <crate> --lib --bins --all-features -- -W clippy::pedantic -A clippy::too_many_lines
```

A task is done for its scope when this prints no `warning:` naming a file in that scope, **and** `cargo clippy --workspace --all-targets --all-features -- -D warnings` is clean (it catches a new `unused_must_use` at a caller and a stale `#[expect]`), **and** `cargo nextest run -p <crate> --all-features` passes with no test edited except a call site whose signature changed.

## Review Focus

1. A cast on a value from a file, request or database turned into `.expect()`: a malformed archive or request would panic a scan or a handler where it used to wrap. Each B and C task's report lists every `expect(` its diff adds, with the source of the value and the argued bound.
2. A rename that reaches a wire name (serde field, SQL text, route, CLI flag). Each B and C task's report includes `git diff main -U0 -- crates | grep -E '^[-+].*"'` with each changed string literal explained (format strings rewritten by a lint are expected).
3. `#[must_use]` on a function whose result a caller drops on purpose: the fix at the caller is `let _ =` only where dropping is the intent, and the report names each one.
4. `needless_pass_by_value` and `trivially_copy_pass_by_ref` moving a clone into a caller's loop: the report names any new `.clone()` the diff adds.
5. The doc step passes with all features but fails in the default-features job (a link inside `#[cfg(feature)]` code): Task A1 checks both builds.

---

## PR A: the doc step (branch `lint-doc-links`, from main)

### Task A1: fix the broken links in private items' docs

**Files:** `crates/taiyaku-core/src/solve.rs` (doc lines near 237–241), `crates/taiyaku-library/src/derive.rs` (`[\`derive\`]` near 2252, 5863, 5874, 6013), `crates/taiyaku-library/src/import.rs` (near 806), `crates/taiyaku-library/src/scan.rs` (near 530), `crates/taiyaku-cli/src/main.rs` (line 4), `crates/taiyaku-serve/src/config_api.rs` (near 188, 1662, 2115), `crates/taiyaku-serve/src/metadata.rs` (near 63, 70, 74, 442, 739, 846), and wherever these unlocated links are (`rg` them): `preview::preview_with_rows`, `rule_patch_from_json`, `preview_rules`, `MATCHED_FILES_LIMIT`, `MAX_PROPOSED_RULES`, `made`, `NoAnswer::Refused`, `NoAnswer::Failed`, `NoAnswer::Missing`, `present`, `resolution`, `list`.

- [ ] **Step 1: List the errors.** Run `RUSTDOCFLAGS="-D rustdoc::broken_intra_doc_links -A rustdoc::private_intra_doc_links" cargo doc --keep-going --workspace --no-deps --all-features --document-private-items`. Expected: 30 errors (26 `unresolved link`, 4 `is both a function and an attribute macro`) and 3 `unclosed HTML tag` warnings.
- [ ] **Step 2: Fix each by its class.** Maths read as a link (`A[i]`) becomes a code span. `[\`derive\`]` becomes `[\`derive()\`]`. An HTML typo gets the backtick it lost. For an unresolved name, find what it became (`git log -S'<name>' --oneline -- crates/`) and link the current item. If nothing replaced it, reword the sentence to describe the current code and list it in the report.
- [ ] **Step 3: Verify both builds.** The Step 1 command must exit 0 with no `warning:` line, and so must the same command without `--all-features` (the default-features job's build).
- [ ] **Step 4: Commit** (doc comments only; `git diff --stat` lists no non-`.rs` file).

### Task A2: widen the doc step, and record it

**Files:** `.forgejo/workflows/ci.yml` (`lint` job's "Doc links" step and its comment, ~lines 100–111; the default-features job's "Doc links", ~line 474), `scripts/check-all.sh` (~151–159 and ~380), `docs/ci.md` (the `lint` row ~line 10 and the paragraphs ~40–64), `docs/status.md`, `docs/notes.md`.

- [ ] **Step 1: Change all four doc invocations** to add `--document-private-items` and set `RUSTDOCFLAGS` to `-D rustdoc::broken_intra_doc_links -A rustdoc::private_intra_doc_links`.
- [ ] **Step 2: Rewrite the why** in the ci.yml comment, the check-all.sh comment and docs/ci.md. Most links live in private items' docs, so the step documents private items to check them. A public item's link to a private helper then resolves, so `private_intra_doc_links` is allowed, and the workspace convention it named stays. Keep "one rule, denied precisely".
- [ ] **Step 3: Watch it fail.** Add a `[\`no_such_item\`]` link to a private function's doc and run the check-all.sh doc step: it must fail. Remove the link and run it again: it must pass with no warning.
- [ ] **Step 4: Record it.** Open and close **O852** in docs/status.md: the open-items five-part edit for opening, then for closing, in this one PR. The row's What: the doc step never read the docs of the library crates' private items, which held 30 broken links. Put the measurement in a short docs/notes.md section.
- [ ] **Step 5: Gate, commit.** Run the full gate (Global Constraints). Then the controller runs the whole-branch review, the claim check, asks the coordinator for the slot, and opens the PR "Check doc links in private items too (closes O852)".

## PR B: pedantic part 1 (branch `lint-pedantic-1`, from main after the corpus-entry fix merges)

Production sites at `6477e725`, without `too_many_lines`: taiyaku-library 66, taiyaku-cli 6, taiyaku-core 0.

### Task B1: taiyaku-library and taiyaku-cli, the mechanical lints

**Scope:** every worklist site in `crates/taiyaku-library/src` and `crates/taiyaku-cli/src` whose lint is **not** `cast_possible_truncation`, `cast_possible_wrap`, `similar_names`, `needless_pass_by_value`, `struct_field_names`, `float_cmp` or `unnecessary_wraps`. At `6477e725`: library `must_use_candidate` 17, `single_match_else` 4, `items_after_statements` 4, `doc_markdown` 4, and 14 more over 8 lints; cli 5 over 3 lints.

- [ ] **Step 1:** Run the worklist for both crates and record the in-scope count.
- [ ] **Step 2:** Apply clippy's suggestion at each in-scope site, or an `#[expect]` with a reason where it reads worse.
- [ ] **Step 3:** Done check (Global Constraints) for both crates, in scope.
- [ ] **Step 4: Commit.** The report covers Review Focus 2–4.

### Task B2: taiyaku-library and taiyaku-cli, the judgment lints

**Scope:** the remaining worklist sites in both crates (library: casts 11, `similar_names` 8, one each of `needless_pass_by_value`, `struct_field_names`, `float_cmp`, `unnecessary_wraps`; cli: `similar_names` 1).

- [ ] **Step 1:** Run the worklist for both crates and record the remaining count.
- [ ] **Step 2:** Fix each under the cast policy and the rename rule (Global Constraints). A `similar_names` pair that mirrors the domain (`left`/`right`, two editions) takes an `#[expect]` rather than a worse name.
- [ ] **Step 3:** Done check. The worklist prints **no** warning for taiyaku-library, taiyaku-cli or taiyaku-core.
- [ ] **Step 4: Commit.** The report covers Review Focus 1–4.

### Task B3: record part 1

**Files:** `docs/status.md`, `docs/notes.md`.

- [ ] **Step 1: Open O851** (the five-part opening edit). The advisory pedantic step drifted from 0 sites after #45 to 907 at #396. This PR cleans library, cli and core production code; the rest and the switch to blocking follow. Add the measurement to notes.md.
- [ ] **Step 2: Gate, commit.** Then the controller runs review, the claim check, the slot and the PR "Clean pedantic lints in library, cli and core (O851)".

## PR C: pedantic part 2 and blocking (branch `lint-pedantic-2`, from main after PR B merges)

Production sites at `6477e725`, without `too_many_lines`: taiyaku-serve 94, taiyaku-read 25.

### Task C1: taiyaku-serve, the mechanical lints

**Scope:** worklist sites in `crates/taiyaku-serve/src` whose lint is not `unused_self`, `cast_possible_truncation`, `similar_names`, `needless_pass_by_value` or `option_option` (at `6477e725`: `must_use_candidate` 14, `redundant_closure_for_method_calls` 7, and 25 more over 15 lints). Steps as Task B1.

### Task C2: taiyaku-serve, the judgment lints

**Scope:** the rest: `unused_self` 16, `cast_possible_truncation` 15, `similar_names` 6, `needless_pass_by_value` 6, `option_option` 5. For `option_option`, an `Option<Option<T>>` that tells an absent field from an explicit null keeps its shape with an `#[expect]`. Steps as Task B2; the done check is the worklist printing no warning for taiyaku-serve.

### Task C3: taiyaku-read

**Scope:** all 25 sites (`must_use_candidate` 10, `doc_markdown` 4, `format_collect` 3, and 8 more). This crate parses untrusted archives, so both casts (`cast_possible_wrap`) take the fallible path. Done when the worklist prints no warning for taiyaku-read.

### Task C4: make pedantic blocking

**Files:** `.forgejo/workflows/ci.yml` (advisory step and comment, ~lines 134–169), `scripts/check-all.sh` (~201–232), `docs/ci.md` (§ "The pedantic lints, and why they are advisory", ~line 2637, and the `lint` row ~line 10), `scripts/pedantic-sites.mjs` (header usage), the three `#[expect(clippy::too_many_lines, …)]` in `crates/`, `docs/status.md`, `docs/notes.md`.

- [ ] **Step 1: Replace the advisory step** with a step named "Clippy (pedantic)", without `continue-on-error`, running `cargo clippy --workspace --lib --bins --all-features -- -W clippy::pedantic -A clippy::too_many_lines -D warnings`. In check-all.sh it becomes `run` with the same arguments and no `|| true`. Point pedantic-sites.mjs's usage line at the same flags.
- [ ] **Step 2: Delete the three `too_many_lines` expects** (the flag allows the lint now).
- [ ] **Step 3: Rewrite the why** in ci.yml, check-all.sh and docs/ci.md, retitling the section "The pedantic lints, and why they block". Advisory output drifted from 0 to 907 sites in four months. Production code only, because tests keep the default lints. `too_many_lines` is allowed because splitting a function for length is a refactor that finds no defect. The pin in rust-toolchain.toml means new pedantic lints arrive only with the PR that moves it, which fixes them or adds one `-A clippy::<lint>` in both files. Delete the `float_cmp` and "not quite empty" text: no longer true.
- [ ] **Step 4: Watch it fail.** Add `pub fn f(x: u64) -> u32 { x as u32 }` to a library module and run check-all.sh: it must exit non-zero at the pedantic step. Then check the same line in a `#[cfg(test)]` module and a 120-line function: both must pass. Revert.
- [ ] **Step 5: Close O851** (the five-part closing edit), with the 0-site measurement in notes.md.
- [ ] **Step 6: Gate, commit.** Then the controller runs review, the claim check, the slot and the PR "Make pedantic clippy blocking on production code (closes O851)".
