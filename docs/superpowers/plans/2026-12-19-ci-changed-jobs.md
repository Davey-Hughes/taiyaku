# CI Changed Jobs Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A pull request runs only the `ci.yml` jobs that read what it changed; `main` runs everything.

**Architecture:** `scripts/ci-changes.mjs` maps the diff's paths to two flags, `rust` and `web`. A `changes` job publishes them as outputs, and the five gate jobs skip on an explicit `false`.

**Tech Stack:** Forgejo Actions, node 26 (`node --test`), git.

**Spec:** `docs/superpowers/specs/2026-12-19-ci-changed-jobs-design.md`

## Global Constraints

- An unlisted path, an empty diff or a failed `changes` job runs every job.
- No JavaScript actions: every job clones with git.
- Comments pass `scripts/check-comments.mjs`; no budget is raised.

## Review Focus

- A Rust or web test starts reading a file outside its own tree: the pull request that adds the read fails until a rule covers it (Task 1).
- A file moves out of a tree: both its old and its new path count (Task 1).
- The base cannot be resolved: the script exits non-zero and prints no flags (Task 1).
- `changes` fails: the five jobs run rather than skip (Task 2).
- A status row is edited beside an unmoved test count: the Rust jobs stay skipped (Task 1).

### Task 1: The script

**Files:**
- Create: `scripts/ci-changes.mjs`, `scripts/status-claims.mjs`
- Modify: `scripts/status-test-count.mjs` (imports `CLAIMS`)
- Test: `scripts/ci-changes.test.mjs`

**Interfaces:**
- `jobsFor(paths: string[], { testCountMoved?: boolean }): { rust: boolean, web: boolean }`
- `statedCounts(text: string): (string | undefined)[]` in `status-claims.mjs`, beside `CLAIMS`
- `node scripts/ci-changes.mjs <base>` prints `rust=<bool>` and `web=<bool>`

- [ ] Write the tests: each row of the spec's table, the unknown path, the empty diff, the cross-tree reads, and the command over a scratch repository.
- [ ] Run `node --test scripts/ci-changes.test.mjs`; expect a missing module.
- [ ] Implement, and run it again; expect every test to pass.
- [ ] Break each rule by hand and watch its test fail.

### Task 2: The workflows, the local gate and the docs

**Files:**
- Modify: `.forgejo/workflows/ci.yml`, `.forgejo/workflows/ios.yml`, `scripts/check-all.sh`, `docs/ci.md`, `CONTRIBUTING.md`, `AGENTS.md`
- Test: `scripts/ci-changes.test.mjs` (reads `ci.yml`)

- [ ] Test that each gate job needs `changes` and carries `if: always() && needs.changes.outputs.<flag> != 'false'`; watch it fail.
- [ ] Add the `changes` job, move the comment guard into it, add the conditions, and add `changes` to `docker`'s `needs`.
- [ ] Remove the `paths:` filter from `ios.yml`'s push trigger.
- [ ] Run the script's tests in `check-all.sh`, and bring the docs in step.
- [ ] Run the tests, the comment guard and a YAML parse.

### Task 3: Prove it on the forge

- [ ] Review the whole branch and report the findings before opening a pull request.
- [ ] Open the pull request; every job runs, since it changes `ci.yml`.
- [ ] Prove the skip with a throwaway docs-only pull request into a throwaway copy of this branch whose pick accepts that copy as the base; the five jobs report `skipped`.
- [ ] After the merge, add `CI / changes (pull_request)` to `main`'s required checks, point the throwaway at `main`, see that it could merge, and close it.
