# CI runs only the jobs a pull request's changes need

Approved by the user on 2026-12-19.

## Intent

A pull request that changes only the iOS app, or only a README, should not wait
for the Rust and web jobs. Every merge to `main` still starts every job; a
newer merge can cancel the runs still going.

Over the 60 merges up to #512, 33 changed nothing the Rust jobs read and
26 nothing the `web` job reads; 18 were iOS alone.

## Approaches

1. **A `changes` job and job-level conditions (picked).** One short job in
   `ci.yml` reads the pull request's diff and the other jobs skip on its answer.
   A skipped job takes no runner, and still posts a status.
2. **`paths:` filters on split workflows.** A filtered-out workflow posts no
   status, so a required check would stay pending and block the merge for good.
   `docker` could not wait on jobs in other workflows either.
3. **An early exit inside each job.** Needs nothing of how the forge treats a
   skip, but every job still takes a runner, pulls its image and clones.

## Design

`scripts/ci-changes.mjs` maps each changed path to the jobs that read it:

| Changed | Runs |
| --- | --- |
| `clients/ios/`, `ios.yml` | none of `ci.yml`'s; `web` for `Resources/AppIcon/`, which a web test reads |
| `web/` | `web`; Rust too for `web/public/theme.js`, which Rust tests read |
| `crates/`, Cargo, toolchain and nextest files | `lint`, `test`, `default-features`, `wasm` |
| `docs/contracts/` | everything |
| other docs, root Markdown | none |
| `docs/status.md` | Rust, only when a test count it states moved |
| anything else, `LICENSE` included | everything |

- **Unknown means run.** An unlisted path, an empty diff or a `changes` job that
  failed runs every job. Only the output `false` skips one.
- **Only a pull request into `main` is picked for.** Retargeting one starts no
  run of `ci.yml` and keeps its statuses, so skips earned against another branch
  would pass on `main`. One into another branch runs every job.
- **The comment guard moves from `test` to `changes`**, since a pull request
  that skips `test` can still add comments. `changes` then becomes a required
  check, added to branch protection once this has merged.
- **`ios.yml` loses its `paths:` filter on pushes to `main`** and keeps it on
  pull requests. It stays unrequired, so an offline Mac blocks nothing.
- `scripts/check-all.sh` still runs everything.

## Why a skip passes a required check

In Forgejo 17.0.2, `services/actions/commit_status.go` posts `skipped` for a
skipped job, and `services/pull/commit_status.go` lowers the combined state only
for a status no better than it. `skipped` ranks above `success`, so it never
does. The same rule would pass jobs skipped because `changes` failed, which is
why their conditions use `always()` and why `changes` must be required.

## Not in scope

Splitting the Rust jobs by crate, and making `ios.yml` a required check.
