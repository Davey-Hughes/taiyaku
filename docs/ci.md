# Continuous integration

Workflows live in `.forgejo/workflows/`, all but one. Forgejo reads
`.github/workflows/` only where a repository has no `.forgejo/workflows/`
([its documentation](https://forgejo.org/docs/latest/user/actions/overview/)), so
`.github/workflows/release.yml` never runs on the forge. It runs on GitHub, on the
repository's mirror there, and publishes the public image: see "The public image".

The notes, the specs and the plans cited here are kept outside the repository.
[AGENTS.md](../AGENTS.md), "README and docs", says how they are cited.

## Jobs

| Job | Runs |
| --- | ---- |
| `changes` | picks the jobs below that a pull request's changes need, with `scripts/ci-changes.mjs` after that script's own tests, then runs the comment guard, `scripts/check-comments.mjs`, and the tests of the release workflow's parts, `scripts/release-tags.test.mjs` — see "What a pull request runs", "The comment guard" and "The public image" |
| `lint` | `cargo fmt --check`, then installs `libarchive-dev` and `libdav1d-dev` by apt for `cargo clippy -D warnings` and `cargo doc --document-private-items -D rustdoc::broken_intra_doc_links`, both `--all-features`, then `cargo check --workspace --all-targets --all-features --locked` at the `rust-version` the root `Cargo.toml` declares — see "Toolchain note" — and last `cargo clippy --lib --bins` with `-W clippy::pedantic -A clippy::too_many_lines -D warnings` — see "The pedantic lints, and why they block" |
| `test` | installs `strace`, `libarchive-dev` and `libdav1d-dev` by apt, then `cargo llvm-cov nextest --workspace --all-features` — runs the tests under nextest's per-test timeout *and* gates their aggregate coverage — then installs node and runs `scripts/coverage-floor.mjs` over a re-rendered JSON report for the per-file half, `scripts/status-test-count.mjs`, and last the tests of the two coverage scripts, of the commit-message script and of the try server, its proxy and the try apps |
| `default-features` | the build a plain `cargo build` makes, with no libarchive or libdav1d installed: fails if the default dependency graph reaches `compress-tools`, any `hayro` crate or any `dav1d` crate, then `cargo clippy -D warnings`, `cargo clippy --lib --bins` with `-W clippy::pedantic -A clippy::too_many_lines -D warnings`, the doc-link check and `cargo nextest run --workspace`, all without features — see "The default-features job, and why RAR and PDF are features" and "The pedantic lints, and why they block" |
| `wasm` | builds `taiyaku-core` and `taiyaku-wasm` for `wasm32-unknown-unknown`, builds the browser package with `wasm-pack`, and runs `scripts/smoke-wasm.mjs` against the compiled module |
| `web` | `pnpm install --frozen-lockfile`, `biome check` (formatting **and** lint), `tsc -b` typecheck, `vitest run --coverage` in `web/`, then `scripts/coverage-floor.mjs` for the per-file half |
| `site` | in `site/`, the home page of taiyaku.app: `cargo fmt --check`, `cargo clippy -D warnings`, and `cargo llvm-cov`, which runs the tests and holds their coverage to a floor — see "The site's jobs" |
| `docker` | **on `main` only (a push, the weekly schedule or a dispatch), after every job above but `site` passes**: builds the image in an isolated buildx builder, runs it until its health check passes, probes three paths and checks its binary holds the commit, then pushes `forge.daveynet.xyz/davey/taiyaku:sha-<7>`, and `:latest` when main holds nothing newer for the app (a refresh re-pushes both, with patched packages, under the same rule); skipped for a push that changed only `site/` — see "The image job" |
| `site-image` | **on `main` only, as `docker`, after `changes` and `site` pass**: builds the site's image, runs it until its health check passes, then pushes `forge.daveynet.xyz/davey/taiyaku-site` with the same tags; skipped for a push that `site` need not check — see "The site's jobs" |

The `test` job's tests run with `TAIYAKU_COMMIT` set to the commit under test,
so `about`'s route test compares the commit `/api/about` reports with a real
40-character hash, and its `dirty` with `false`, because a commit passed in is
never marked. Where it is unset, as `check-all.sh` leaves it unless one is
exported before the script runs, both sides are what `taiyaku-serve`'s build
script read from git: HEAD, with `dirty` true when tracked files differed from
it, or `null` and `false` where it read no commit.

The `test` job installs node for its five node steps: the per-file floor, the
test count, and the tests of the two coverage scripts, of the commit-message
script and of the try server, its proxy and the try apps. `rust:1-trixie` carries none,
and the per-file floor is a node script because it is the *same* script the `web` job runs — see "The other half" below
for why one file rather than two.

The `wasm` job is the one worth keeping even when it feels redundant. The design
depends on the core being shareable between the browser reader and a future
native shell, and that property is easy to destroy accidentally — a single
dependency that assumes threads or links a native library will do it. Without a
gate, the breakage stays invisible until the reader is being built, by which
point the offending dependency is load-bearing.

### What a pull request runs

**A pull request into `main` runs the jobs that read what it changed. A push to
`main` runs the app's jobs, the site's or both. Every other event runs them all,
and so does a pull request into another branch.**
Retargeting a pull request starts no run of `ci.yml` and keeps its statuses, so
skips earned against another branch would pass on `main` for a diff nobody
judged. The `changes` job gives the paths to `scripts/ci-changes.mjs`:

| Changed | Runs |
| --- | --- |
| `clients/ios/`, `ios.yml` | none of the six, except: the Rust jobs for `scripts/`, both of whose scripts `scripts/try-app-icons.test.mjs` runs in `test`; and those with `web` for `Resources/AppIcon/`, which that test reads too and whose light icon `web/tests/favicons.test.ts` reads |
| `web/` | `web`; the Rust jobs too for `web/public/theme.js`, which `taiyaku-serve`'s tests read; and `site` too for the files `site/tests/app.rs` reads |
| `site/` | `site` |
| `.cargo/` | the Rust jobs and `site`, since cargo reads the root's config from `site/` too |
| `crates/`, `Cargo.toml`, `Cargo.lock`, `rust-toolchain.toml`, `.config/nextest.toml` | the Rust jobs: `lint`, `test`, `default-features` and `wasm` |
| `docs/contracts/` | the Rust jobs and `web` |
| the rest of `docs/`, and Markdown at the root | none |
| `docs/status.md` | the Rust jobs, only when a test count it states moved, since `test` checks that count |
| `.gitignore`, `deny.toml`, `scripts/comment-budget.json` | none: no job here reads the first two, and `changes` reads the last |
| `names-and-paths.yml`, its scripts and their tests | none, since `names-and-paths.yml` runs those tests itself |
| `.github/workflows/release.yml`, `scripts/release-tags.sh` and its tests | none, since `changes` runs those tests itself |
| `Dockerfile`, `LICENSE`, `deploy/`, and the rest of `scripts/` but `ci-changes` and `ci-volumes.sh` | the Rust jobs and `web` |
| anything else | all six |

A moved file counts under both its paths. `ios.yml` and `advisories.yml` pick
their own pull requests, with a `paths:` filter.

**On a push to `main`, a commit that changed only `site/` skips the five jobs of
the app and its image**, so a new line on the home page does not rebuild and
redeploy the app. `.gitignore` and `scripts/comment-budget.json` may change with
it: a new picture or comment there often needs one, and neither reaches an image. Any other commit runs all five, whichever of them it needs,
because the app's image holds the commit it was built from. `site` and
`site-image` run by the table above. The runner clones `main`'s tip, which can be
a later merge than the one the run is for; the commit's own changes are then not
at hand, and every job runs. So does a push of more than one commit. A skip also means that the next push does not repair
a failed run: rerun that run, or dispatch one on `main`. `ios.yml` leaves out a
push that changed only `site/` with `paths-ignore`.

**The six jobs skip on a condition, not a `paths:` filter, because they are
required checks.** A workflow its filter leaves out posts no status, and a
required check with no status holds the merge for good. A skipped job does post
one, `skipped`, and Forgejo 17.0.2 ranks that above `success`
(`modules/structs/commit_status.go`), so a required check passes on it.

**That is also what makes a broken `changes` dangerous.** A job whose `needs`
failed is skipped by default, and the skips would pass. So each condition is
`always() && needs.changes.outputs.<flag> != 'false'`: a job skips only when told
`false`, and a `changes` that fails at any step runs all six, since the runner
publishes no outputs from a failed job. A re-run whose pull request has moved on
fails there too, because its skips would be posted on the commit it left.
`changes` is itself a required check, `CI / changes (pull_request)`, since a
comment failure would otherwise block nothing. A branch from before `changes` existed never
reports it and waits until it is rebased.

**A test that starts reading a file outside its own tree needs a rule**, or the
pull request that breaks that file skips the test. `scripts/ci-changes.test.mjs`
looks for `../` paths in `crates/`, `web/` and `site/` that reach a name at the
repository's root, and fails when no rule runs the job for one. It does not see a
path built another way, such as `join("../..")` and then a name, and it can
mistake one split across lines from its `CARGO_MANIFEST_DIR` for a file beside it.

### The doc-link check, and why it denies one lint rather than warnings

**`RUSTDOCFLAGS="-D rustdoc::broken_intra_doc_links -A
rustdoc::private_intra_doc_links" cargo doc --workspace --no-deps
--all-features --document-private-items`**, in the `lint` job and in
`check-all.sh` beside it. The `default-features` job runs it again without
`--all-features`, for a link that resolves only when a feature is on.

An unresolved `[`name`]` sends the reader to a symbol that does not exist, and
**a rename is how it happens**. One shipped: #92 renamed `missing_members` to
`missing_by_edition` and left `EditionCard::missing`'s own `See
[`missing_members`]` behind, which survived that branch's gate, its CI *and* a
mutation sweep and was found by reading. Adding this also turned up two more
unresolved links and two ambiguous ones — `[`derive`]`, which is both this
module's function and the built-in attribute macro, and so resolved to neither
until it was written `[`fn@derive`]`.

**It documents private items, because in a library a link in their docs is
otherwise never read.** Without `--document-private-items`, `cargo doc`
documents a library crate's public items alone, so a link in a private
function's or a private module's doc is never resolved, and a rename that
breaks it passes. Documenting them turned up 30 broken links in their docs
(O852; the notes, "O852: the doc-link check reads private items' docs
(2026-12-10)").

**`-D warnings` here would be wrong and would not survive.** The other rustdoc
lint that fires in this workspace is `private_intra_doc_links`, and linking a
public item's doc to the private helper it delegates to is this codebase's own
convention: `browse::missing_by_edition` names `member_clause`, `home` names
`LIST_CAP`, `search` names `TRIGRAM_MIN`. There were **79** of those against
the **4** genuine link errors when this was added, so denying warnings
wholesale would have failed on the first run and been deleted by the end of the
week. With private items documented, such a link resolves to the helper's own
entry, but the lint fires on it all the same, so the check allows it and the
convention stays. One rule, denied precisely.

**It is cheap because `--no-deps` is doing the work**: documenting the
workspace's own crates and nothing they depend on.

### The default-features job, and why RAR and PDF are features

`taiyaku-read` reads RAR through libarchive, a C library, behind its
`rar-libarchive` feature, and draws PDF pages through hayro, which is pure
Rust, behind its `pdf-hayro` feature; `taiyaku-serve` decodes AVIF custom covers
and reader pages through libdav1d behind its `avif-dav1d` feature. `taiyaku-library`,
`taiyaku-serve` and `taiyaku-cli` pass the applicable features down, and all
three are off by default, so a plain `cargo build` needs neither libarchive nor
libdav1d nor their headers, reads no RAR or PDF, and cannot decode AVIF.
Full-size reader pages already stored as AVIF still pass through as their
original bytes without a decoder. `lint` and
`test` build with `--all-features`, installing `libarchive-dev` and
`libdav1d-dev` from Debian's archive for them, and `wasm` builds two crates
that never reach `taiyaku-read`, so without this job nothing would compile the
default build, or run the tests that pin how it refuses a RAR or a PDF: by
name, saying this build of taiyaku reads no RAR, or no PDF.

The AVIF feature pins `image` from the
[`fix/avif-essential-properties` branch](https://github.com/Davey-Hughes/image/tree/fix/avif-essential-properties).
Keep that branch published while the pin is in use so Cargo can fetch the
revision. It retains the upstream fixes for dav1d exhausting its input
without producing a picture and for mismatched alpha dimensions. It also
honors `SpecCompliance::Strict` for AVIF, selecting mp4parse's Normal mode.
This rejects a primary image with an unsupported essential crop or layer
selection instead of rendering the wrong region or resolution. The parser
checks alpha separately and can omit an unsupported alpha item while still
returning the primary image. Taiyaku opts in for AVIF decoding; other formats
still use the crates.io release. Remove the pin when a compatible release
includes both decoder fixes and the AVIF compliance option.

hayro needs nothing installed, so PDF is a feature for another reason: on by
default, every crate that depends on `taiyaku-read` would have to declare
`default-features = false` for a build to leave it out, and this job would no
longer prove the refusal (decision D1 of
the spec `2026-12-09-pdf-reading-design.md`).

`default-features` installs no libarchive or libdav1d, and that is the point.
Its first step after the tools fails when `cargo tree --workspace -e
normal,build,dev --prefix none`, with no features, holds `compress-tools v`, or
starts a line with a crate whose name starts `hayro` (`hayro`, `hayro-jbig2`,
`hayro-jpeg2000` and the rest) or `dav1d` (`dav1d`, `dav1d-sys`), so a
checkout whose path holds either name does not trip it, and prints the crates
that pulled them in. The `dev` edges are there because a dev-dependency that
turned any of those features on would reach every default test build: it would
link libarchive or libdav1d into it, or compile the PDF backend in and so stop
the tests that pin a build without one (`cfg(not(pdf))`) from running, without
a word. No build fails for hayro, so for PDF the guard is the only check. Then
clippy, clippy's pedantic lints on production code, the doc-link check and
`cargo nextest run --workspace`, all without features. Of the two pedantic
steps, only this job's compiles the production code under `taiyaku-read`'s
`#[cfg(not(rar))]` and `#[cfg(not(pdf))]`, since the `lint` job's builds with
every feature on, which compiles that code out. `check-all.sh` runs the same
steps after the test job's, on a machine that has libarchive and libdav1d, so
there the guard is what shows the default graph does without them; and its full
run refuses to start at all without libarchive's (`pkg-config libarchive`) and
dav1d's (`pkg-config dav1d`) development files, naming the packages to install,
because the lint and test jobs need them (`rar-libarchive` and `avif-dav1d`).

`compress-tools` comes from the owner's fork on GitHub, pinned by commit in
the workspace's `[patch.crates-io]` until a release carries its fixes (O382).
The fork's `taiyaku-rar` branch is the only ref that holds that commit, so it
is kept, and not moved, until the patch goes.
Cargo loads a patch's source whenever it resolves the workspace, with the
feature or without it. The image build's two Rust stages fetch it from there
whenever they rebuild, and `advisories.yml`'s fetch step does on every run.
The four Rust jobs of `ci.yml` fetch it only when their git volume does not
already hold it (see "Build volumes, and what a run keeps"). So if the ref
moved or went, those four jobs could stay green from the volume while the
image build and `advisories.yml` failed, and the four would fail too once the
volume was cleared.

### The workflows that are not jobs

`pr-title.yml` runs when a PR is opened, edited, reopened or pushed to, and fails when
the title plus ` (#N)` is over 72 columns. It is a workflow of its own because
`ci.yml` lists no `types:` under `pull_request`, so it runs on opened, reopened and
pushed to, never on `edited`; adding `edited` there would start its jobs on every
description edit. `pr-title.yml` costs a clone and one request. Its status,
`pr-title / check (pull_request)`, becomes a required check on `main` once added to
branch protection — that step is separate, since the check's status does not exist
until the first run against a PR.

`names-and-paths.yml` runs when a PR is opened, edited, reopened or pushed to, and
fails when its title, its description, its commits or its files hold a name from the
name list, a real home path or a tailnet host. It is a workflow of its own for the
reason `pr-title.yml` is: an edited title or description changes its answer. It also
runs on a push to `main`, where it blocks nothing. Its status,
`names-and-paths / check (pull_request)`, becomes a required check on `main` once
added to branch protection, after the first run has reported it, so it carries no
`paths:` filter. See "The names-and-paths check" below.

`merge-message.yml` runs after every push to `main`. It rebuilds each new commit's
message from its PR's title and description with the wrapper the forge serves
(`wrap-commit.js`) and fails on any difference, and on a commit with no `(#N)`. It
cannot block a merge — it runs after the commit is on `main` — so a red mark on
`main` is the signal that a merge bypassed the wrapper. It skips a forced push, whose
range is not a set of new merges. A shallow clone, or a directory with no repository,
is an error (exit 2) instead of a skip: either can lack the pushed-from commit after
an ordinary push, so a skip there would pass a run without reading a commit.
It is a workflow of its own because `ci.yml` also fires on pull requests, the weekly
schedule and dispatch, where no commit landed on `main`; a job there would run on those
triggers too. It carries no `paths:` filter because the check is on the commit message,
not on the files the commit touches — every push to `main` must be checked.

**The scripts behind these three ask the forge that runs them.** They take its
address from `FORGE_URL`, or else from the runner's `FORGEJO_SERVER_URL`, and the
repository from `FORGEJO_REPOSITORY`, and stop with exit 2 where one is missing.
Neither has a default, because the job's token is sent to that address: with one, a
fork's run on another forge would send its token to the default. The wrapper is a
file in the forge's own `custom/public/assets/js/`, which Forgejo serves under
`/assets/` at every address that reaches it, the runner's included. A forge without
that file fails `pr-title.yml` with `wrapper download failed: HTTP 404`.

`mutants.yml` is dispatched by hand and **gates nothing**. It is not in the table above,
it is not in `check-all.sh`, and no pull request waits on it. See "Mutation
testing, and why it cannot be a gate" below.

`advisories.yml` runs `cargo deny check advisories` on pushes to `main`, a
dispatch, a weekly schedule, and pull requests that touch the lockfile, the
manifests or its own configuration. Nothing in `ci.yml` waits on it, so a newly
published advisory cannot hold up the image. See "The advisory check" below.

`ios.yml` runs on the optional `macos` host runner on every push to `main` that
changed more than `site/`, and on pull
requests that touch `clients/ios/**`, `docs/contracts/**`, `LICENSE`,
`scripts/coverage-floor.mjs` or itself, plus `workflow_dispatch`. Its single
`test` job runs the `TaiyakuKit` SwiftPM unit tests on macOS
(`swift test --no-parallel --enable-code-coverage --package-path clients/ios/Packages/TaiyakuKit`),
holds their coverage to its floors ("The iOS gate" below), and runs `xcodegen`
plus a generic iOS Simulator app build (`clients/ios/README.md`).
It sets `TAIYAKU_SKIP_LOOPBACK_TESTS=1` to skip the tests that connect to a
server they start themselves, because the runner's sandbox blocks `127.0.0.1`
TCP connections. Each of them, or its suite, carries the `.needsLoopback` trait
from the package's `TestSupport` target, and
`grep -rn needsLoopback clients/ios/Packages/TaiyakuKit/Tests` finds them all. Run
`swift test --no-parallel` locally without that variable when sign-ins, redirects,
cookies (`AuthenticatedSessionPool`), downloads or the timeouts for a server that
does not answer change. Default `swift test`
and `ios.yml` always run `ProgressServerStubContractTests` (every `"server"`
verdict in `docs/contracts/position-saves.json`) and
`CheckedPositionSaveProbeTests`, while the longer randomized suites
`ProgressFuzz` and `YSeqSuite` stay skipped unless
`TAIYAKU_RUN_PROGRESS_PROBES=1` is set. When a PR touches iOS progress sync,
`ReaderProgressSession`, `ProgressStore`, or server `saves.rs`, run them
locally in addition to `swift test`:

```bash
TAIYAKU_RUN_PROGRESS_PROBES=1 swift test --package-path clients/ios/Packages/TaiyakuKit --filter 'ProgressFuzz|YSeqSuite'
TAIYAKU_RUN_PROGRESS_PROBES=1 FUZZ_BOOK=1 swift test --package-path clients/ios/Packages/TaiyakuKit --filter ProgressFuzz
TAIYAKU_RUN_PROGRESS_PROBES=1 Y_KIND=spread Y_SKEW=60.0 swift test --package-path clients/ios/Packages/TaiyakuKit --filter YSeqSuite
TAIYAKU_RUN_PROGRESS_PROBES=1 Y_KIND=book Y_SKEW=-300.0 swift test --package-path clients/ios/Packages/TaiyakuKit --filter YSeqSuite
```

Use `FUZZ_SKEW`, `FUZZ_RANGE`, `FUZZ_SEEDS`, `FUZZ_LOG`, `Y_KIND`, `Y_SKEW`,
`Y_RANGE`, `Y_SEQ`, `Y_LOG`, or `TAIYAKU_PROBE_SUMMARY=1` to narrow or log a
run (`clients/ios/README.md`). iOS Simulator tests
are not run in CI because the runner's sandbox blocks `CoreSimulatorService`;
they remain a local check, for which "The iOS gate" below has a command. That
command leaves out the UI tests of the trial and the unlock, scheme
`TaiyakuStore`, and so does the app build here, which uses the scheme `Taiyaku`
(`clients/ios/README.md`, "Testing the purchases").
`ios.yml` is its own workflow, and never a required status on `main`, so an
offline macOS runner never blocks pull requests or `ci.yml`'s `docker` job.
`concurrency` cancels superseded runs on the same pull request or branch so
pushes made while the Mac is offline do not pile up.

`--no-parallel` runs one test at a time. `swift test --help` calls it the
default, but without the flag Swift Testing starts every test of a target that
no `.serialized` suite holds back, and most of `AppUITests` then queues for the
main actor. A suite's `.timeLimit`, a stub's held answer and the app's own
12-second metadata timeout all keep counting in that queue, so on a busy Mac
they can run out before the test gets its turn, and the test fails with nothing
wrong in the code.

The app build runs twice into one derived data directory, and the step fails
unless the second app's `Info.plist` holds `TAIYAKU_COMMIT` under
`TaiyakuGitCommit`, the key Settings → About reads. Xcode writes that file and
`clients/ios/scripts/inject-build-info.sh` then adds the commit to it. Only the
`inputFiles` entry on that script's phase in `clients/ios/project.yml` holds the
two to that order. Tried without it, every build from empty still came out right,
and every rebuild ran the script first, after which Xcode wrote the file without
the commit.

### Test settings stay in memory

An iOS test that needs its own settings opens `InMemoryUserDefaults(suiteName:)`,
or `EphemeralUserDefaults`, which holds one. What a test writes to a suite from
`UserDefaults(suiteName:)` is saved by macOS's settings service, `cfprefsd`, and
`removePersistentDomain` does not undo that. Measured on macOS 27, each suite that
was written and then removed left an empty 42-byte file in `~/Library/Preferences`
and kept one more handle on that directory open in `cfprefsd` for a while. The files
pile up over the runs on a Mac, and once `cfprefsd` has about 512 files open, no app
on it can save its settings.

`InMemoryUserDefaultsTests` fails on a call of `UserDefaults(suiteName:)` or
`UserDefaults()`, and on `UserDefaults.standard`, in any file under the package's
`Tests`, and names the line. `AppEnvironment` and `DirectionCoordinator` have no
default for their settings, so a test that passes none does not compile.

## The local mirror, and the one thing it cannot mirror

`scripts/check-all.sh` reproduces the six gate jobs above, in the same order with
the same flags, whatever the branch changed, the `changes` job's tests and
comment guard, and the names-and-paths check, so the local gate and the CI gate
cannot drift. That claim was false between M5a and 2026-08-07: the script said "three
jobs" and reproduced three while CI had grown a fourth, so **a TypeScript change could take the local
gate green having had nothing run against it at all**. The `wasm` job had
drifted the narrower way over the same period — its two `cargo build`s were
mirrored, but not the `wasm-pack` package build or the smoke run, which is the
only thing anywhere that *executes* the generated module.

The `Build volumes` step of the four Rust jobs and `site` is CI's alone, and the script
does not mirror it: a local target directory already persists between runs.

Skips are named twice, once where they happen and again in a closing summary
that refuses to print a bare `all green` when anything was skipped:

```
all green, except NOT MEASURED:
  - standing corpus checks (TAIYAKU_CORPUS unset)
  - the wasm job (--no-wasm)
  - the web job (web/node_modules absent — run `pnpm -C web install`)
```

The check at the declared Rust version runs locally only where its toolchain is
already installed. CI installs that toolchain; the script never downloads one,
and names the check under `NOT MEASURED` instead.

The corpus checks and web's browser tests are what the script measures and the
forge cannot: CI has no corpus and no browsers. Its web typecheck also reads the
wasm package, rebuilt just before unless `--no-wasm` is given, where CI's `web`
job has none.

### What to run before a push

**`scripts/check-all.sh --local-only`, and not the full run.** The six jobs are
required checks on the pull request, so running them here as well finds a failure
sooner, but it is CI's run that holds the merge. The mode keeps what CI cannot do
in time, or at all:

| Runs | Why here |
| --- | --- |
| the browser tests | CI has no browsers |
| the corpus checks, when `TAIYAKU_CORPUS` is set | CI has no corpus |
| the check for Rust sources that `.gitignore` hides | CI sees only a missing module |
| the wasm package build, then web's typecheck | CI's `web` job has no package, so nothing there checks web against the binding |
| the names-and-paths check | it reads the commits before they are pushed |
| `cargo fmt`, the comment guard, the lockfile, web's lint | they are quick |

Without a corpus nothing in it links libarchive or dav1d, so it does not ask for
them. The browser tests need the wasm package too: with none on disk, as in a new
worktree, Vite cannot scan their dependencies up front and reloads their pages in
mid-test. `--no-wasm` skips the build, and a run that could not make the package
says so.

What it gives up is time to a red result: a clippy, test, coverage or wasm smoke
failure shows first on the pull request. Run the tests for what you change while working,
and the full script when waiting on CI would be slower.

It closes with `local checks green, CI's jobs not run` and never with `all green`,
so a report that quotes the closing line says which of the two ran.

### When only the browser tests are red

The browser tests sometimes fail over something the branch did not touch. A branch
may be pushed on such a run when all of this is true:

1. Every other step of `scripts/check-all.sh --local-only` passes. The run stops
   at the browser tests, so with `TAIYAKU_CORPUS` set, run it again with
   `--no-web` for the corpus checks that come after them.
2. The branch changes neither the failing tests nor the code they cover. Read
   that strictly: a test that draws the whole app covers whatever the app draws.
3. Each failing test passes three times out of three when its file is run again
   on that branch: `pnpm -C web run test:browser tests/<file>`.
4. The pull request's text names each one.

CI must still be green before the merge. It has no browsers, so a fault that only
those tests catch would reach `main`: when in doubt whether a test covers what the
branch changes, ask. Any other red run needs the maintainer's word before the push.

## Two profiles, and the gate that took an hour

**Setting `TAIYAKU_CORPUS` used to cost far more than the corpus job itself.**
The script exports it before the `test` job, and that job is an *unfiltered*
`cargo test --workspace --all-features` — the `corpus::` filter belongs to the
separate corpus job below it. So a local gate run with a corpus present ran all
thirteen standing checks twice, both times in **debug**, and ran the two one-off
measurement modules as well. `geometry_experiment` fingerprints roughly 1.4
million Lanczos3 crops: about a minute under `--release`, about forty without.
Measured rather than estimated — one gate run was killed at **1h09m** still
inside that single test, and another at over 25 minutes without reaching the
second corpus pass.

**Fixed by giving the two jobs the profiles they each want**, rather than by
documenting a workaround:

- The `test` job runs `env -u TAIYAKU_CORPUS cargo test --workspace
  --all-features`. Removing the variable drops the corpus checks and both
  experiment modules, and makes the job a *truer* mirror of CI, which has no
  corpus and never ran any of them. **4.4 seconds.**
- The corpus job runs `--release`. It is not a CI job, so the mirror above does
  not depend on its profile. **6.9 seconds** warm; about 1:13 the first time,
  since `[profile.release]` is `lto = "thin"` with `codegen-units = 1`.

The whole gate — all four jobs plus the corpus — now takes about **15 seconds**
warm.

**What that gives up, and how to get it back.** Integer overflow panics and
`debug_assert!` are compiled only under `debug_assertions`, and this repository
has two of the latter that matter: `PageRange::new`'s "page range must not be
inverted" and `Run::paired`'s equal-length check, both in
`taiyaku-core/src/lib.rs`. The debug `test` job exercises both through the unit
tests; the release corpus job cannot fail on either over real material.
`scripts/check-all.sh --corpus-debug` runs that pass in debug instead — worth
doing when touching `PageRange`, `Run::paired`, or arithmetic on page and slot
indices, and not otherwise. The script says which profile the corpus job used,
right above the run, so a reader does not have to remember this page.

The experiment modules are still not filtered out of the test target: a
one-off measurement that silently stops being *compiled* is the failure their own
assertions exist to prevent. What changed is the gate's environment, not their
gating — each module's header names the command it is meant to
be run with.

**CI stays in debug, and that was measured rather than assumed.** The obvious
next step after the split above is to make CI match — the local corpus job got
much faster under `--release`, so why not the forge. It is the wrong move here,
for three reasons that are properties of *this* CI rather than of release builds
in general:

- **Only the dependencies are kept between runs.** Every job above clones with
  `git init` and a `--depth 1` fetch into a fresh container, and cargo rebuilds
  whatever is older than its source, so every run still compiles the
  workspace's own crates from nothing (see "Build volumes, and what a run
  keeps"). That is the part a release profile slows, and it has no warm second
  run to pay off across.
- **There is no corpus.** CI's `test` job runs the unit suite alone — 4.4
  seconds in debug. The tests release actually speeds up are the thirteen
  standing corpus checks, and CI skips every one.
- **`[profile.release]` is tuned for the aligner, not for compiling.**
  `lto = "thin"` with `codegen-units = 1` is the slowest configuration to build,
  across an `axum`/`tokio` tree.

Measured cold, with an empty `CARGO_TARGET_DIR`, which was CI's condition on
every run when this was measured. The release figures, and the 64 seconds drawn
from them below, were not re-measured with the build volumes:

| Profile | `cargo test --workspace --all-features --no-run` |
| ------- | ----------------------------------------------: |
| debug   | 22.5 s |
| release | 1 m 26.3 s |

So release would cost CI about 64 extra seconds per run to save a 4.4-second
test suite, and give up overflow checks and both `debug_assert!`s while doing
it. The local gate and CI therefore run the same `test` job in the same profile,
and the mirror in `scripts/check-all.sh` holds exactly — the release profile
appears only in the corpus job, which is the one thing CI does not have.

**The lockfile check *is* mirrored, and until 2026-08-09 it was not.** This
document used to carry that as a permanent gap: CI's install builds
`node_modules` from nothing, while running the same command locally would
delete a working install and rebuild it on every gate run, so the one property
it checks — that `package.json` and the lockfile agree — went unchecked, and a
drifted lockfile passed `check-all.sh` to fail the forge.

pnpm closes it, because it has a command that is that check and nothing else:
`pnpm -C web install --frozen-lockfile --lockfile-only` verifies the lockfile
satisfies `package.json` without touching `node_modules`. **Measured across
three consecutive runs: 249ms, 239ms and 237ms.** Verified by adding a
dependency the lockfile had never seen — the gate was green before the step
existed and failed after it, naming the package:

    specifiers in the lockfile don't match specifiers in package.json:
    * 1 dependencies were added: is-odd@^3.0.1

It is run directly rather than piped, because a pipe masks the exit code — which
was caught while writing the probe, and is exactly how a gate stops gating.

## Bounding a test's runtime: nextest and the job timeout

Two independent bounds, added on `o39-test-timeout` to close O39: nothing in
this repository bounded a test's runtime before this branch, and CI did not
run nextest at all — the `test` job ran `cargo llvm-cov`, which wraps
`cargo test`, which has no timeout. A regression that stopped a loop
terminating would have hung the forge until the runner's own limit rather than
failed it.

`.config/nextest.toml` bounds a **test**, precisely and by name:
`slow-timeout = { period = "30s", terminate-after = 3 }` marks a test `SLOW`
at 30 s and kills it at 90 s. The mark was sized off a bisection of the whole
workspace rather than guessed, when nothing in 639 tests exceeded 0.75 s.
**The kill is sized off `SETTLE`, not off the slowest test.** Many of
`taiyaku-serve`'s tests wait on a fingerprint pass for at most
`test_support::SETTLE`, 60 s, and a wait that runs out fails naming what it
waited for. A kill at or before 60 s ends the test first, and the run shows a
bare `TIMEOUT` with nothing to say which wait hung; at 90 s the wait's own
message prints first. A test that hangs outside such a wait pays for that: the
run waits 90 s for its kill rather than 60. An override exempts the tests in
every file `--ignore-filename-regex` exempts from both coverage steps above except
`borrow_frequency.rs` and the five `test_support.rs`: its filter names tests,
not files (read from the filter against the files on 2026-11-16; this said
nine of fourteen on 2026-11-06, and twelve, the regex's whole count, on
2026-08-18) — the standing corpus checks, three `corpus::tests::` helpers that
only assert how `TAIYAKU_CORPUS` is validated and touch no material, and the
one-off experiment modules — at a 60 s `SLOW` mark with no `terminate-after`,
which is what makes a `slow-timeout` advisory rather than a kill:
`geometry_experiment` in the debug profile against a real corpus runs 40+
minutes, and a global kill would destroy that measurement every time
someone ran one.

`timeout-minutes: 30` on every job but `docker` and `site-image` bounds a **job** — the only thing that
can catch a hang outside a test, such as a stalled `curl` in one of the six
tool-install steps across this file or a `cargo build` that never finishes.
It is 30 minutes by the owner's ruling of 2026-12-26, applied uniformly
rather than tuned per job. It was 10 by the ruling of 2026-11-20 (O415), when
the slowest job in the forge's runs that "Build volumes, and what a run keeps"
times was `test` on the storage server's runner: 8 min 25 s with its build volume empty
(run 1026) and 6 min 44 s with it kept (run 1028). It was 20 by the ruling of
2026-12-08: in fourteen `ci.yml` runs between 1471 and 1538, `test` and `default-features` on that runner took 7.6 to 9.1 minutes where they finished, and
in runs 1471, 1497 and 1538 one of them reached 10 and was stopped; the desktop
runner ran the same jobs in 2.4 to 4.1 minutes. On 2026-12-26 one of the two
reached 20 on the storage server runner and was stopped four times, in runs 3189, 3193
(twice) and 3197: in 3189 and 3197 all 8,048 tests had passed and only the
coverage report and later steps were left. A second try in 3197 and
`default-features` in 3206 finished there in 15.5 and 16.0 minutes; the desktop
runner took 4.0 to 9.2 for the same jobs that day. A stopped `test` job on `main` also means no image, since `docker` needs
it. A job the bound stops ends on
`context deadline exceeded` from the runner's reads of
`/var/run/act/workflow/SUMMARY.md` and `pathcmd.txt`, which reads like a
Docker fault and is not one. Neither bound subsumes the other: the per-test
bound cannot see a hang outside a test,
and a job timeout alone produces a red step naming nothing — the same defect
this file already rejected once in `--fail-under-file-lines`'s own case, see
"Proving the gate gates" below.

`cargo-nextest` is installed the same way as the other three tool binaries in
this file — a checksummed prebuilt release tarball rather than `cargo
install`, the pattern `cargo-llvm-cov` sets directly above it in this same
job and `wasm-pack` sets in the `wasm` job: this job only runs the tool,
never links against it. `cargo-nextest-0.9.140-x86_64-unknown-linux-musl.tar.gz`
is **9,605,767 bytes** (≈9.2 MiB), pinned to digest
`bc2a998567816eef7b087b920036f49fb89aa2a8a603f6a3d84098be160b62c5`, computed
here from that artefact rather than copied from upstream, since nextest
publishes none of its own for its release assets. The URL was confirmed to
resolve and download before being wired in:
`get.nexte.st/0.9.140/x86_64-unknown-linux-musl`, nextest's own install
shortlink, was tried first and **404s**, so the GitHub releases URL above is
the one that works. `tar -tzf` confirms the archive holds `cargo-nextest` at
the tarball root — the same shape as the `cargo-llvm-cov` step directly
above it — which is why `tar -xzf … -C /usr/local/bin` places it correctly
with no subdirectory to strip, and `cargo nextest --version` then reports
`cargo-nextest 0.9.140`. It is the fourth such binary this workflow fetches,
after `cargo-llvm-cov`, `node` and `wasm-pack`, a fourth install sized and
checksummed the same way as those three.

`strace` is the one tool this workflow takes from Debian's archive rather than
a pinned tarball (`libarchive-dev`, a library's headers, is the other package
it takes from there), installed in the `test` and `default-features` jobs and
in `mutants.yml`'s sweep.
O104's three tests — two of `atomic`'s and one of `stamp`'s — prove that a
staged file is synced after its last write and before it is renamed into
place, and its directory after, and nothing a
test can read tells a synced file from an unsynced one, so each re-runs itself
as a child under `strace -f -qq -y` and asserts on the syscalls. **They fail
rather than skip without it**, unlike the `NOT MEASURED:` shape `format`'s
`tar` test uses, because they are the only guard on a crash destroying a
reader's file and a skip is a green run that measured nothing. So in the sweep
the install is not optional either: without it the baseline run of
`taiyaku-read` or `taiyaku-library` fails and the sweep reports no verdict.
The checksum reasoning above does not carry over — it exists because a GitHub
release asset can be replaced in place, while apt checks every package against
the archive's signed Release file — and neither does the version reasoning,
since the four flags the tests use all predate trixie's strace 6.13 by a
decade.

**Not measured:** no timing comparison against `cargo install cargo-nextest`
was taken. The only paragraph on this pattern that measured the alternative
it beat is `wasm-pack`'s above — a multi-minute compile, rejected in favour
of a 2.9 MB prebuilt binary — and this step inherits that precedent rather
than re-measuring it; the gap is stated rather than left silent.

Switching the `test` job's runner from `cargo llvm-cov` to
`cargo llvm-cov nextest` was measured for a side effect before it shipped:
nextest runs each test in its own process, which can move coverage — see
the project notes, O39, for the comparison and why neither coverage gate is at
risk from the resulting few lines of run-to-run variance.

The per-test bound was triggered on the forge itself, not only reasoned
about: the branch's first push carried a deliberately non-terminating test,
and the `test` job failed by name at 153 s, then passed at 117 s on the exact
revert. `docs/status.md` and the project notes, both under O39, carry the full
measurement record.

### `NOT MEASURED:` is invisible without a nextest override

Found on the library scanner branch, and it recurs anywhere a test guards
itself and skips — `taiyaku-serve/src/tests.rs`'s
`one_work_that_cannot_be_forgotten_does_not_stop_the_others` set the pattern
first, and `taiyaku-library/src/watch/tests.rs`'s
`a_root_that_cannot_be_written_falls_back_to_the_short_interval` repeats it: a
test that cannot force the condition it exists to pin — root ignores `chmod
0555`, here, because **CI's** `test` job runs inside `rust:1-trixie` with
no `user:` directive, so every step in it executes as root ("Jobs", above,
and the comment on "executing as root in the test container" in the `test`
job's own steps). `check-all.sh` has no container of its own — it is a shell
script that runs the same commands as whichever user invokes it, so locally
the `chmod` ordinarily does restrict and the test measures rather than
skipping; it is CI's containerised job, not `check-all.sh` itself, that
reliably hits the guard. Either way, the test
prints `eprintln!("NOT MEASURED: …")` naming itself and returns, rather than
asserting something the setup did not actually arrange.

**That line is silent in the job this repository actually gates on.** The
`test` job runs `cargo llvm-cov nextest --workspace`, and nextest — like
plain `cargo test` — captures a passing test's stdout and stderr and shows
none of it. `--nocapture` (`cargo test`'s flag; nextest's own is
`--no-capture`) is what would surface it, and `check-all.sh` passes that only
to the two `corpus::` invocations near the end of the script (`run cargo test
--workspace --all-features corpus:: -- --nocapture --test-threads=1` and its
`--release` sibling), never to the main `cargo llvm-cov nextest` run this
section is about. So a test that self-skips in the main suite would pass green,
and the one sentence saying it measured nothing would go nowhere anyone
running the gate normally will see it — a skip nobody is told about reads
exactly like a pass, which is the opposite of what the pattern exists for.

**That is closed for this test, by the override this section's title names.**
`.config/nextest.toml` carries

```toml
[[profile.default.overrides]]
filter = "test(a_root_that_cannot_be_written) + …"
success-output = "final"
```

`final` prints a passing test's captured output in the summary at the end of
the run, with no `--nocapture` needed anywhere the binary is invoked —
including the `cargo llvm-cov nextest` run `check-all.sh` and `ci.yml` both
use, neither of which passes one. So under root, where the `chmod` buys
nothing, the `NOT MEASURED:` line does reach the log.

The filter names eight self-skipping tests: the four `CAP_DAC_OVERRIDE` ones in
`taiyaku-library`, `taiyaku-serve`'s
`one_work_that_cannot_be_forgotten_does_not_stop_the_others` — the test that
set the pattern, and which this section previously left out —
`taiyaku-read`'s `a_hand_written_tar_is_one_gnu_tar_can_list`, which skips
where `tar` is not on `PATH`, and the fingerprint pass's
`lower_renices_and_idles_this_thread_alone` and `a_worker_runs_niced_and_idle`,
which skip where `renice` or `ionice` is not on `PATH` or the thread is already
lowered. It also names a module, `jxl::process_tests`, whose priority tests
skip where `renice`, `ionice` or `nice` is not on `PATH` or the process
is already near niceness 19. Two of the four this section first named were added
*after* the override and not added to it, which is this trap arriving a second time in the
same branch.

**A new self-skipping test does not join it by itself.** nextest's `filter`
selects tests by name, not by what they print, so there is no expression that
catches the pattern — writing `eprintln!("NOT MEASURED: …")` in a new test
means editing `.config/nextest.toml` in the same commit, or the line goes
nowhere again.

Nothing here re-plumbs `--no-capture` into the main run — that would
un-capture *every* passing test's output, trading one invisible line for
thousands of visible ones on every green run. The trap is worth naming so the
next branch that reaches for this pattern outside `corpus::` does not assume
the sentence its test prints reaches anyone: a claim that depends on a
permission actually holding needs a second home that is not stderr in the
main job — a comment at the assertion it stands in for, and a line in
`docs/status.md` naming what could not be measured, the way the scanner
branch's own notes entries name what could not be measured rather
than leaving a silent skip to speak for itself.

## The coverage gates

Three gates in CI, for web, Rust and the iOS package, and **five CI steps** — web and
Rust each run an aggregate check and then a per-file one, and iOS runs both in
one step. They are gates rather than reports: each fails its job rather than
filing a number somewhere, though a red `ios` job does not hold a merge ("The
iOS gate" below). A fourth gate, for the code that only an iOS build compiles, is
local: no CI job runs it. Every one in CI was **proven
by regression** before being written up — see "Proving the gate gates" below —
because an unproven gate is indistinguishable from no gate. For iOS that holds
for the floor of one file; its total, its file count and its module check were
proven on made-up reports, in `scripts/coverage-floor.test.mjs`. So were the
checks of the local one, in `scripts/ios-simulator-coverage.test.mjs`.

The home page in `site/` has a floor of its own, on its total alone: see "The
site's jobs".

| | aggregate step | per-file step | set in |
| --- | -------------- | ------------- | ------ |
| web | four thresholds — `statements`/`branches`/`functions`/`lines` | four floors, and ≥161 files in the report | `web/vite.config.ts`; `scripts/coverage-floor.mjs` |
| Rust | `--fail-under-lines 91` | one floor, on lines, ≥72 files in the report, and a file for every workspace crate | `ci.yml` and `check-all.sh`; `scripts/coverage-floor.mjs` |
| iOS | 94, on lines | one floor, 65, on lines, ≥121 files in the report, and a file for every module of the package | `scripts/coverage-floor.mjs`, for both |
| iOS-only code, **local** | 84, on lines | no floor; every source file with such code is in the report | `scripts/ios-simulator-coverage.mjs`, for both |

Five steps, but **three kinds of failure**, and it is worth being plain about
which catches what, because each is invisible to the others:

- **the tree regressing overall** — what the aggregate thresholds see;
- **one file that is *in* the report and has stopped being tested** — which no
  aggregate can see, because a 400-line module going dark moves a workspace total
  by half a point. Proven below, for web and Rust;
- **files that have left the report entirely** — which no *per-file* check can
  see either, because a file that is absent is a file nothing visits. Only the
  count sees a collapse, and only the count catches a one-character edit to a
  glob taking 14 files out of the gate for less than half a point on every
  metric — and, four times now, doing it without tripping the count either:
  until 2026-08-14 at `minFiles: 50`, again until 2026-09-11 at 59, again
  until 2026-09-19 at 101, and again until 2026-10-28 at 108.

No gate is a separate job. `cargo llvm-cov nextest` *runs* the tests, so it
replaced the `test` job's `cargo test`; `vitest --coverage` runs the same two
projects the `web` job already ran, so `pnpm -C web run test:coverage` replaced
the separate `test` and `test:jsdom` steps. The cost is instrumentation on a
build both jobs already paid for, not a second cold compile. **Rejected
alternative:** a dedicated `coverage` job, which would have duplicated the whole
workspace build for the Rust half.

**What the per-file halves added to that bill.** On the Rust side, one extra
`cargo llvm-cov report --json` — and it is not a second test run. It re-renders
the profile data the aggregate step already produced: no rebuild, no re-executed
test binary. **Measured here three times against the existing profile data:
0.176s cold, then 0.128s and 0.131s.** The instrumented run it sits beside was
**7.68s**; that figure is the one taken when the step was written and is carried
forward rather than re-measured, since re-measuring it means paying for a fresh
instrumented pass to learn something already known. Either way the ratio is not
close: the report pass is under two percent of the run.

It is a separate command rather than another flag because `--text` and `--json`
are mutually exclusive, and dropping the text table would cost the `test` job its
only human-readable coverage output.

The `test` job also now pays a node install it did not pay before —
`node-v26.7.0-linux-x64.tar.xz`, **33.5 MB** (`content-length: 33539588`,
confirmed against nodejs.org), checksummed and extracted. The same fetch the
`wasm` job already makes, measured there at **1.4–1.6 seconds** on this
development machine across three runs; see "Running the compiled module in CI"
for that measurement and for why a tarball beats a dual-toolchain image. **That
is a local figure, not a runner one** — no runner network was reachable to time
it — but it is the cost the job took on, and it bought the Rust half the check
`--fail-under-lines` cannot express.

### The numbers, and where they came from

Measured on this machine on 2026-08-09, on the commit that set the thresholds.
Each threshold is **two points below measured, rounded down to a whole number**,
and the measured figure sits beside it in the source so a later reader can see
the headroom without re-running anything.

*The web statements and branches rows read 98.07% and 94.44% until 2026-08-10,
when a review re-ran the suite and got 98.03% and 94.38%. Corrected from
`web/coverage/coverage-summary.json` rather than from the text table. Neither
threshold moves — 98.03 and 94.38 still round down to 96 and 92 — so the gate
was never set wrong, only this document's record of what it was set from, and
no run of it could have caught that. The same two figures were wrong in
`web/vite.config.ts`'s comment beside the thresholds and in one bullet of
`docs/status.md`, while a second bullet a few lines further down that same
document had already recorded 98.03% for the same run — the repository
disagreeing with itself in two places about one measurement, which is the
signal a re-measurement was owed.*

| gate | metric | measured | threshold | set in |
| ---- | ------ | -------- | --------- | ------ |
| web | statements, aggregate | 97.72% | 96 | `web/vite.config.ts` |
| web | branches, aggregate | 94.05% | 92 | `web/vite.config.ts` |
| web | functions, aggregate | 99.16% | 97 | `web/vite.config.ts` |
| web | lines, aggregate | 99.31% | 97 | `web/vite.config.ts` |
| Rust | lines, aggregate | 92.28% (2026-11-12, Rust 1.100.0) | 91 | `--fail-under-lines`, in `ci.yml` **and** `check-all.sh` |
| Rust | lines, **per file** | 74.48%, `taiyaku-serve/src/lib.rs` | 57 | `scripts/coverage-floor.mjs` |
| web | **files in the report** | 168 (2026-10-28) | 161 | `scripts/coverage-floor.mjs` |
| Rust | **files in the report** | 92 (2026-11-02) | 72, and every workspace crate present | `scripts/coverage-floor.mjs` |

**The four web *aggregate* rows are measured 2026-09-12, on the branch that
closed O103, and the margin they carry was worked for rather than found.** They
read 97.49 / 93.99 / 99.10 / 99.17 on 2026-08-14 and 97.42 / **92.80** / 99.16 /
99.22 a month later — `branches` down to **0.80** over its threshold from the
2.38 it was set with. O98 left them as they stood, on the ground that whether 92
still holds is a judgement rather than a transcription; O103 is that judgement,
and it went the way this file's own rule says it must. **92 did not move.** The
arithmetic is under "Why the branches margin narrowed" below and the run is in
the notes under "O103: the branches margin, and what was actually under
it". The Rust *per-file* row moved with
the same run — `taiyaku-serve/src/lib.rs` at **74.48%** against a floor of 57 —
and the second summary table further down had named `truth.rs` at 73.68% for it,
a file that has since reached 100%. Two rows for one figure, disagreeing; both
now read the measured one. Counts and worst-file readings are transcriptions and
are corrected on sight; the four aggregate *thresholds* are judgements and are
not.

The Rust rows are recomputed from `target/rust-coverage.json` on 2026-08-18,
under the gate's own `--ignore-filename-regex`. They previously read 93.95%,
`truth.rs` at 73.68%, and 43 files against 32 — figures from before the test
modules moved into files of their own and before the scanner's crate grew,
and none of them survived checking. **The gate was green throughout**: every
threshold is derived by `scripts/coverage-floor.mjs` from the data rather
than typed in beside this prose, which is why the prose could go stale
without anything failing. That is the pattern `docs/status.md` warns about,
appearing in the document that describes the gate.

*The Rust aggregate row read 93.64% against a threshold of 93 from that
recomputation until 2026-11-12, when Rust 1.100.0 changed what a line's
coverage counts. It now carries the 1.100.0 reading and the owner's threshold
of 91, which is not the two-points rule's figure; see "Why the Rust floor is
91, and the toolchain is pinned" below.*

The four web per-file floors have their own table under "The other half" below,
beside the lowest file each was derived from **and the lowest file today**,
which are not the same and stopped being the same without a run saying so.

**The minimum file counts do not follow the two-points rule, and are not meant to.**
They are counts, not percentages, and the failure they exist to catch is not a
slide — it is a collapse. Web carries eight of margin (161 against 169) because a
looser number is too loose to catch the near miss recorded below, where a
one-character edit to a glob drops 14 files and every percentage stays green.
**It was 50 against 57 until 2026-08-14, and by then the tree had grown past
it**: the same near miss reached 52 files and 50 let it through. Seven is the
rule; the number under it has to be re-derived as web/src grows.
Rust is not held by a margin alone: a count floor cannot catch a crate leaving
without going stale, so every workspace crate is checked by name as well. The
floor and the reason are under "Why the Rust `minFiles` is 72, and a crate check
holds the rest" below.

**The Rust per-file floor is loose by construction and that is stated rather than
apologised for.** The spread between the workspace's best-covered file and its
worst is too wide for one number to catch a module sliding from 95% to 80%. The
five lowest on a clean tree, re-measured 2026-08-18:
`taiyaku-serve/src/lib.rs` 78.75%, `taiyaku-cli/src/credits.rs` 82.51%,
`taiyaku-core/src/regions.rs` 85.71%, `stump/resolve.rs` 87.61%,
`taiyaku-library/src/watch.rs` 87.76%. (It read `taiyaku-serve/src/truth.rs`
73.68% at the head of that list on 2026-08-14; that file's **lines** now measure
100.00% — its 93.75% is the *regions* column, which is not what this floor
reads — and `lib.rs` is 78.75% rather than the 77.85% recorded beside it.)
Every one of
them fell on 2026-08-14 without a line of implementation changing, when the
test modules moved out of the files they test — see "Why the Rust per-file
floor exists" below. What 57
catches is a module that stops being tested *at all* — see "Why the Rust
per-file floor exists" below, which is the arithmetic that fixes the number.

**Lines only on the Rust side, and the other three metrics are refusals rather
than oversights.** `branches` is `count: 0` on all 60 files — llvm-cov emits no
branch data without a nightly flag, verified by counting: zero files report a
non-zero branch count — so any floor on it would fail every file. `regions` and
`instantiations` read far below lines on `match`-heavy and generic code (lowest
measured 2026-08-14: 72.22% regions on `taiyaku-serve/src/truth.rs` and
**25.00%** instantiations on `stump/cache.rs`), so they would need their own
numbers for no signal the line floor does not already give.

The Rust figure is the workspace total with the files below ignored;
without them it read **71.46%** lines on 2026-08-14, when eleven were ignored,
and the difference is not work anyone did
— it is code nobody intends to run in CI, which is the whole reason the
exclusions exist. `taiyaku-cli/src/main.rs`, this branch's long pole, went from
43.79% to **95.82%** regions and 97.23% lines when it was measured; its test
module now lives in `taiyaku-cli/src/tests.rs` and the file reads 95.83% lines,
1,012 of the 1,056 that remain.

**Two points, rather than one or five.** v8 counts what the run loaded, so an
unrelated change to which files a test imports moves the web figures by
fractions; one point would make the gate flap. Five would let a whole module
regress in silence. The margin is a compromise and the regression proofs below
record exactly what it does and does not catch.

### The iOS gate

`swift test` has no threshold of its own, so `scripts/coverage-floor.mjs` holds
the total as well as the floor for one file. It counts the sources of
`TaiyakuKit` alone; SwiftPM's report lists the package's tests and its
dependencies too.

Measured on 2026-12-29 with the loopback tests skipped, as CI skips them:
96.46% of lines, 61,062 of 63,301, in 129 files. The lowest is
`DownloadManager.swift`, 71.58%. The floor for the total is two points under
the 96.46%, rounded down. The one for a file is loose, as Rust's is: it only has
to notice a file that is no longer tested. The file count is eight under the 129,
and a module that leaves the report whole is caught by name.

**The gate is weaker than the other two in two ways.**

- **It does not hold a merge.** The `ios` run is no required check, so a red one
  stops nothing, and with the Mac offline there is no run. `check-all.sh` does
  not run it either; `clients/ios/README.md` has the commands.
- **Its figure leaves code out.** `swift test` makes a macOS build, so code for
  iOS alone is not compiled and is not in this figure. It has one of its own,
  at the end of this section. What only the loopback tests reach counts as not
  covered: with them, `DownloadManager.swift` was at 93.08% on 2026-12-28, before
  #636 changed that file.

The floor is a step of its own, after the tests, so that a red run says which of
the two failed, and the app build still runs after a red floor. A missing report,
or a runner without node, fails the step.

The job's bound is 35 minutes. Green runs took 10 to 20 on 2026-12-29, before
coverage was on, and one on `main` (3420) with every test green was stopped at 25
in the app build, because the Mac it shares with other builds was loaded.

Proven by regression on 2026-12-29: without `LibraryRefreshButtonViewTests` the
total stayed at 96.04%, over its floor, and the script exited 1 with

    coverage-floor: 1 file/metric pair(s) below the per-file floor:
      TaiyakuKit/Sources/AppUI/LibraryRefreshButton.swift  lines 8.51% < 65%

**When the floor is red.** Get CI's figure with the command in
`clients/ios/README.md`, then list the lines of a file that no test reached:

```bash
CODECOV="$(dirname "$(swift test --show-codecov-path --package-path clients/ios/Packages/TaiyakuKit)")"
xcrun llvm-cov show -instr-profile "$CODECOV/default.profdata" \
  "$CODECOV/../DownloadEngineTests.xctest/Contents/MacOS/DownloadEngineTests" \
  clients/ios/Packages/TaiyakuKit/Sources/DownloadEngine/DownloadManager.swift | grep -E '\| +0\|'
```

The binary is that of a test target which uses the file's module. No file can be
exempted: the 65 is one number for all. CI does not count what only loopback
tests reach, so test that against a stubbed `URLProtocol` too (`StubServer` in
`TestSupport`). Code that needs a window can have one:
`LibraryRefreshButton.swift`, `TapGuard.swift` and `SteadyTextFieldHeight.swift`
stay over 65% only through tests with an AppKit window or a renderer. The 94 and
the 121 go up once full runs in CI stay three points, or more than eight files,
above them, in a pull request that says so. They never go down to let one pass.

Three tests also depend on the Mac that runs them: on its fonts
(`BookReaderPreferencesEdgeTests`), its SF Symbols (`MangaReaderViewEdgeTests`)
and the height of a line of text (`SteadyTextFieldHeightTests`). A macOS update on
the runner can turn them red with no change in the repository.

**The code for iOS alone has a floor that only a local run checks.** The runner's
sandbox blocks the simulator, so no CI job can. `scripts/ios-simulator-coverage.mjs`
runs the package's tests on an iPhone simulator, the loopback tests among them, and
counts the lines whose `#if` conditions hold in an iOS build and not in a macOS
one. It fails when a test failed, when the total is under its floor, and when a
source file with such lines is missing from the report. **Run it before merging a
change to such code or its tests**; `clients/ios/README.md`, "Unit Tests (SwiftPM)",
says how.

Measured on 2027-01-01 on an iPhone 17 Pro simulator with iOS 26.5: 86.53% of the
iOS-only lines, 26,325 of 30,420, in 69 files, with 4,669 tests passed and 5 skipped.

| Module | Covered | Lines |
| ------ | ------- | ----- |
| `ReaderEngine` | 90.98% | 17,521 of 19,258 |
| `AppUI` | 79.07% | 8,672 of 10,967 |
| `DownloadEngine` | 68.49% | 50 of 73 |
| `TaiyakuDesign` | 67.21% | 82 of 122 |

The floor is 84, for the total alone: two points under the 86.53%, rounded down.
Another model of iPhone may give another figure; none was measured. A file has no
floor of its own. Three files are at 0%, so one number for every file could only be
0: `QRScannerSheet.swift`, the camera behind the scanner, `ContinuedProcessing.swift`,
iOS's background processing, and the part of `StoreKitPurchaseStore.swift` that talks
to the App Store. Tests of a package on a simulator have none of the three. The UI
tests in `clients/ios/StoreTests` buy and restore, outside this figure. The 84 goes up
with new tests of such code, in the pull request that adds them, and never goes down
to let one pass.

**This floor sees only a large loss.** By arithmetic on that run, not by a run with
tests taken out, 772 covered lines can go before the total is under 84%, which is
3% of them. Ten files have more covered lines than that:
`BookReaderViewController.swift` (3,362), `MangaReaderViewController.swift` (3,155),
`TaiyakuBookReaderViewController.swift` (2,817), `TaiyakuBookReaderView.swift`
(2,095), `AppRouter.swift` (1,432), `LibraryView.swift` (1,401),
`BookReaderView.swift` (1,380), `SeriesDetailView.swift` (907),
`MangaReaderView.swift` (861) and `SourcesView.swift` (858). If no test reached one
of these any more, the command would fail. It would pass if that happened to any
other file alone. So it does not see one small file lose its tests: with none of the
100 lines of `ChipStrip.swift` covered, the total is still 86.20%. Nor does it see
919 new lines that no test reaches. How many lines each suite alone
reaches was not measured. The command prints the figure of every file and how many
tests passed and were skipped, and only comparing those with an earlier run's shows
such a loss. Nothing keeps them, so save the output of a run.

### Why the branches margin narrowed, and what was actually under it

**Nothing regressed.** Measured 2026-09-12, by splitting the report against
`git log`: the 66 files that were in the tree on 2026-08-14 measure **93.96%**
branches — the 93.99% recorded for them then — and the 42 that arrived in
between measure **90.91%**, carrying 97 of the 203 uncovered branches on 38% of
the branch mass. No web source file was deleted or renamed in that window, so
the two sets are exactly the old tree and the new work. Had the 42 landed at the
tree's own rate the total would still have read 93.96% and the margin 1.96. The
whole 1.19-point slide is dilution by new code arriving three points below the
tree, which is a thing a gate should notice and this one could not: the
aggregate was green at every commit on the way down.

**Half the uncovered branches were three idioms, and the largest was a
duplicate.** Of the 203: **30** were the false arm of
`err instanceof Error ? err.message : String(err)`, at 40 sites across 21 files
— four of which had already grown a private one-line helper for it, three under
the name `messageOf` and one under `message`. 26 were race guards
(`if (cancelled) return`, `if (seq !== latest.current) return`), 35 were `??`
fallbacks and 38 defensive early returns of the `if (!current) return` shape.

**So the fix was mostly to remove branches rather than to test them.** The forty
sites became one `messageOf` in `web/src/message.ts`, tested once: 78 fewer
branch locations, 30 fewer uncovered, and the aggregate moved 92.80 → 93.69
without a single assertion about an unreachable state. A branch that exists only
because forty files spell the same ternary is not coverage the gate wants; it is
a subtraction no test anybody would write could pay back.

**The remaining nine were bought honestly, and the choice of which nine is the
point.** The `?? fallback` and `if (!current) return` branches are states the
code refuses, and a test for one asserts that an impossible thing is handled —
the definition of the theatre this gate exists to avoid. The race guards are the
opposite: each is reachable the moment two reads are in flight, and taking one
out changes what a person sees. Nine were pinned (`Users.tsx` ×2, `Library.tsx`
×2, `Series.tsx` ×2, `RuleEditor.tsx` ×2, `Search.tsx`), every one of them
hand-mutated and watched to fail — see the project notes for the list. The
**`cancelled`-on-unmount** guards were deliberately left alone: React 19 warns
on nothing when state is set after unmount, so a test for one would pass with
the guard removed, which is a test that passes against its own defect.

**Lines, not regions, for Rust.** llvm-cov reports regions below lines on
`match`-heavy code — 90.65% against 93.64% here, re-measured 2026-08-18 (it
read 92.27% against 93.95%, from the same stale report as the table above) —
so gating both would mean two
numbers to maintain and re-derive for no additional signal. One gate, on the
metric whose meaning a reader guesses correctly.

### The ignored Rust files, named

`ci.yml`'s comment used to say these were "named in `docs/ci.md`". They were
not — the claim was a forward reference to a section nobody had written, false
from the day it landed until this one. Here they are, with a reason each:

| ignored | reason |
| ------- | ------ |
| `taiyaku-cli/src/geometry_experiment.rs` | a gated one-off measurement module; it fingerprints roughly 1.4 million crops when it runs, and a gate run was once killed at 1h09m inside it |
| `taiyaku-cli/src/region_experiment.rs` | the same: a gated one-off measurement, not a code path the reader takes |
| `taiyaku-cli/src/truth_population.rs` | the same: a gated one-off measurement, reading 480 hand-drawn boxes over 45 pages to derive `detect.rs`'s size band, ink floor and smear gap rather than guess them |
| `taiyaku-cli/src/model_experiment.rs` | the same: a gated one-off measurement, scoring phase 3's model candidate against the same 45 pages for a head-to-head table a person reads — asserts only that it measured something, never which detector wins |
| `taiyaku-cli/src/band_sweep.rs` | the same: a gated one-off measurement, scoring eight component-size bands over those 45 pages so `BAND` is read off a table rather than argued for |
| `taiyaku-cli/src/book_experiment.rs` | the same: a gated one-off measurement, aligning whole books at sixteen settings and scoring each against hand-made keys, for the tables in the project notes |
| `taiyaku-cli/src/borrow_frequency.rs` | the same: a gated one-off measurement, walking the corpus to count how often a reader meets a gap and who lends the page — added to the regex in `bc0f318` and to this table on 2026-08-14, having matched in between without being listed |
| `taiyaku-cli/src/corpus.rs` | cannot execute without `TAIYAKU_CORPUS`, which CI does not have |
| `taiyaku-serve/src/corpus.rs` | the same |
| `taiyaku-library/src/corpus.rs` | the same — added by the library scanner branch (the standing scan/derive check over real material) and matched by `/corpus` from the day it landed, listed here on 2026-08-18 having been exempt without being named, exactly as `borrow_frequency.rs` was |
| `taiyaku-read/src/corpus.rs` | the same — added with `taiyaku_read::read_book`, the books work's standing check that every EPUB under `$TAIYAKU_CORPUS/books/` reads, and matched by `/corpus` from the day it landed |
| `taiyaku-cli/src/score_corpus.rs` | the same |
| `taiyaku-serve/src/test_support.rs` | `#[cfg(test)]` scaffolding, and a third category rather than a gated module: cargo-llvm-cov's default exclusion drops a file whose basename contains `tests` and so misses this one, for want of an `s` |
| `taiyaku-serve/src/stump/http/test_support.rs` | the same |
| `taiyaku-read/src/test_support.rs` | the same, and the first of the five that is not only `#[cfg(test)]`: `taiyaku-read`'s `test-support` feature exposes it to `taiyaku-library`'s tests, since O104's strace harness serves `stamp` as well as `atomic`. Since O117 `taiyaku-serve` and `taiyaku-cli` enable it too, for its `TempDir`. Matched by the existing alternation from the day it landed, and listed the same day |
| `taiyaku-read/src/index_cache/test_support.rs` | the same, behind the same feature: one method, which gives a file's stamp without its modification time, for the tests of `taiyaku-read` and `taiyaku-serve` |
| `taiyaku-library/src/test_support.rs` | the same, and like `taiyaku-read`'s also behind a `test-support` feature, which `taiyaku-serve` and `taiyaku-cli` enable for their tests: one copy of each fixture that files a directory planted by SQL under a library as the add would. Matched by the existing alternation from the day it landed, and listed before its branch merged |

**The regex matches `/corpus.rs` by path segment, and that is the sharp edge.**
A *new* `corpus.rs` added to a crate that is **not** corpus-gated would be
excluded silently, and its coverage would leave the number without leaving a
trace. Nothing like that exists today — verified, not assumed, and **re-measured
on 2026-08-14 from `cargo llvm-cov report --json` with and without the flag: 54
files without the regex, 43 with it, and the eleven that disappear are exactly
the eleven above.** *The table has since grown to fourteen — `taiyaku-library`'s
`corpus.rs` on 2026-08-18, `taiyaku-read`'s `test_support.rs` with O104 and
`taiyaku-library`'s with the overlapping-libraries PR 3 — then to sixteen with
the books work's `taiyaku-read` `corpus.rs` and `book_experiment.rs`, and to
seventeen with `taiyaku-read`'s `index_cache/test_support.rs`. The 2026-08-14
figures in this paragraph are left as measured.* The workspace reads **71.46%** lines without the regex
(7,573 of 10,598) against **93.95%** with it (6,735 of 7,169), both
re-measured the same way.

Both pairs of counts are roughly 40% of what this paragraph carried on
2026-08-12, and no test was deleted: 2026-08-14 is the day the `#[cfg(test)]`
modules moved into their own files and left the report. The *gap* between the two
figures widened from 8.91 points to 22.68, which is the same effect read from
the other side — the ignored files are nearly all test-driven measurement
modules, so removing test code from the report left them looking far worse than
the code that stays.

*Why the raw counts are here and the percentages alone are not.* An earlier
pass of this section carried 88.62% and 97.53%, taken from profile data one
commit older. Nothing was wrong with either number when it was written, and a
reader re-measuring today would get neither — which is indistinguishable from
a stale document. The counts make the claim checkable: divide them.

**This table said "four" while listing six, then listed eight while nine
matched, and that is worth recording rather than quietly correcting.**
`band_sweep.rs` and `score_corpus.rs` were in the regex and had never been in
the table; `truth_population.rs` and `model_experiment.rs` were added on
2026-08-12 without the paragraph below them being re-read; `borrow_frequency.rs`
entered the regex with `bc0f318` and reached this table on 2026-08-14, found by
counting the two reports rather than by reading the list. So a count written
once as a measurement has now drifted four times while the list beside it
stayed authoritative — the same lesson `scripts/status-test-count.mjs` exists
for, arriving in the one document that explains that script. **A per-site list
is checkable; a count is not** — and the fourth drift shows the converse edge:
the list is only authoritative if something puts new entries *into* it, which is
why the diff below is worth running when a file joins the regex and not only
when a crate joins the workspace. The seventeen rows above are the list; every number
in this paragraph is derived from them and was re-measured, not carried
forward.

**That check is now half a gate rather than wholly a ritual.** This paragraph
used to end "re-run that diff when adding a crate", and asking a reader to
remember a thing is the weakest form of a check there is. The per-file floor
script now asserts the file count itself — 82 on 2026-09-13, 40 required — so a
regex that quietly swallows far more files than these rows name fails the job instead of waiting to
be noticed. Only *half*, because the automated half sees the count and not the
names: a regex that dropped one file while a new crate added one would net to
zero and pass. So the diff is still worth running when adding a crate, and it is
now a confirmation rather than the only thing standing between the exclusion list
and silent growth:

    env -u TAIYAKU_CORPUS cargo llvm-cov --workspace --all-features --summary-only > /tmp/all.txt
    env -u TAIYAKU_CORPUS cargo llvm-cov --workspace --all-features --summary-only \
      --ignore-filename-regex '(band_sweep|book_experiment|borrow_frequency|geometry_experiment|model_experiment|region_experiment|truth_population|score_corpus|/corpus|test_support)\.rs$' > /tmp/gated.txt
    diff <(awk '{print $1}' /tmp/all.txt) <(awk '{print $1}' /tmp/gated.txt)

Both commands above run the tests. To diff the file lists alone against profile
data that already exists, `cargo llvm-cov report --json --output-path …` twice
costs about a tenth of a second each and rebuilds nothing.

`resolver.ts` is deliberately **not** excluded on the web side. It is untested
because it imports `taiyaku-wasm` as a value and no test loads it — a
testability problem with a fix, not a property of the code deserving permanent
amnesty.

### Why `coverage.include` is set explicitly

This is the single most important line in the web gate, and the shortest proof of
it is this. Set `include: ['nope/**/*.ts']` — a directory that does not exist —
and vitest reports:

    Statements   : Unknown% ( 0/0 )
    Branches     : Unknown% ( 0/0 )
    Functions    : Unknown% ( 0/0 )
    Lines        : Unknown% ( 0/0 )

**and exits 0.** Measured, by doing it. Every one of the four thresholds passed
against nothing at all. A gate whose input is empty does not fail loudly; it
reports success, and a typo in one glob is enough to get there.

The reason is the thing to carry away. **v8 instruments what the run loaded**, so
a file no test imports is not reported at 0% — it is *absent*. The headline then
answers "is the code we test tested?", to which the answer is always yes, and in
the degenerate case there is no code at all and the answer is still yes.

The milder version of the same failure was the first one measured, when the block
landed: the default `include` reported **98.43% over 15 files**, while 50 were
inside the gate and the real figure was **48.13%**. A gate built on the default
would have enforced nothing while reading beautifully.

That is why `include` is set explicitly and why exclusions are named one at a
time with a reason, never as a wildcard. It is also why the gate grew a minimum
file count: no threshold *value* can defend against `0/0`, because `0/0` is not a
number that failed a comparison — it is a comparison that never happened. See
"Why `minFiles` is 161, and was 59 for too long — four times now" below.

**The `.tsx` half of that glob is inert, and was assumed rather than measured
until 2026-08-10.** `include` reads `['src/**/*.ts', 'src/**/*.tsx']`, and the
second entry contributes nothing: vitest's coverage `include` resolves a `*.ts`
pattern across its whole extension list, so `['src/**/*.ts']` alone reports the
same file count and the same figures. Measured by running it, at 57 files then
and re-confirmed at 66, again at 108, and again at 115 since. The entry is kept because it is what a reader expects to see and costs
nothing, but the document should not have claimed it was doing work.

**`--coverage.include` cannot be repeated on the command line.** Passing the
flag twice does not union the patterns — the last one silently wins. This
branch's first baseline measurement came from a run whose reported file list did
not match the flags it was invoked with, and the discrepancy was only caught by
counting files. Set it in `vite.config.ts`, where it is one value, and never
reach for the flag.

### Read the JSON, not the table

`reporter: ['text', 'json-summary']` produces two views and they do not agree on
what a file list is. **The text table omits every file at 100% on all four
metrics.** At the thresholds above it printed **18 file rows against the JSON's
57 files** — 39 fully covered files simply absent, measured by counting both; the
JSON holds 115 files as of 2026-09-19 and the table's omission rule is unchanged.
The gap was recorded as 28 rows against 50 files when this branch began, which
is the earlier reading carried forward rather than a second measurement here.

The totals are identical; only the rows differ. But anyone reading the table as
an inventory — "these are the files in the gate" — reaches a false conclusion,
and that is the same failure mode as the 98.43% above, one layer down. Take
per-file figures from `web/coverage/coverage-summary.json`.

### Proving the gate gates

The web and Rust gates were regressed on purpose, and every output is recorded
because the result was repeatedly not what the plan expected; "The iOS gate"
has its own proof. Four proofs follow, one per check: the two aggregates fire
(and one of them says nothing useful when it does), and the two per-file steps
exist because of what the aggregates were measured *failing* to notice.

**Rust — fires, and says nothing.** Re-measured 2026-08-14 on the tree where
the test module lives in `taiyaku-cli/src/tests.rs`: `#[ignore]` on all **100**
of its tests took `main.rs` from 95.83% to **11.84%** lines and the workspace
from 93.95% to **81.32%**. `--fail-under-lines 93` exited **1**, and restoring
the file returned it to 0.

It read differently while that module was inline in `main.rs`, and the
difference is worth keeping rather than overwriting: 84 tests then, taking
`main.rs` to **2.12%** and the workspace to **82.19%**. `main.rs` bottomed out
near zero because the ignored tests were *in* it, so their own covered lines
went with them; today they are in another file, and the 11.84% that remains is
`main.rs` being exercised by `tests/cli.rs` and by the other modules' tests —
which is a truer reading of what one module's suite is worth. The workspace
figure barely moved between the two (82.19% against 81.32%) because the same
work disappeared from a report a third the size.

Its failure output is worth knowing: **cargo-llvm-cov prints no message at all.**
Counted on that same run: **9,165 bytes to stdout, all of it the ordinary
coverage table, and zero bytes to stderr.** Nothing names the threshold, the
metric or the shortfall. A CI log will show a red step whose output looks exactly
like a passing one, so read the `TOTAL` row against the 91 in `ci.yml`. vitest,
by contrast, names each unmet threshold explicitly.

That is still true of `--fail-under-lines`, but the Rust half is no longer silent
end to end, and this is the run that shows it: with those 100 tests ignored, the
per-file floor step after it printed

    coverage-floor: 1 file/metric pair(s) below the per-file floor:
      crates/taiyaku-cli/src/main.rs  lines 11.84% < 57%

and exited 1 — the file, the metric and the number it missed, in the same format
the web half uses. Both halves of the Rust gate were therefore observed firing on
one regression: the aggregate silently, and the floor by name.

**`cargo llvm-cov --fail-under-file-lines` exists and was rejected, measured
rather than assumed.** The flag was present in 0.8.7, pinned when this was
measured, and is in the 0.9.1 pinned now — `cargo llvm-cov report --help`
lists it alongside `--fail-under-lines`, `--fail-under-regions`
and `--fail-under-functions` — so the obvious question is why a script does work
a flag already does. Run against this tree at `--fail-under-file-lines 80` it
exits **1** having written **7995 bytes to stdout, all of it the ordinary
coverage table, and zero bytes to stderr.** It names neither the file that
tripped it nor the threshold it tripped. That is a red step above a 45-row table
with no indication which row is the reason — the same defect as the paragraph
above, one layer worse, because now there are 45 candidates rather than one
`TOTAL`. Checked in `scripts/coverage-floor.mjs` instead, where the failure can
say what to open first. **The cost of that choice** is a node install in a Rust
container and a script kept in step with two workflows; it was paid because a
gate nobody can act on is a gate that gets disabled.

**Web — fires, but not on everything, and the reason is structural.** Skipping a
whole suite is *not* reliably enough:

| suite skipped | statements | branches | exit |
| ------------- | ---------- | -------- | :--: |
| `viewport.test.ts` | 94.71% | 89.70% | **1** |
| `Annotations.test.tsx` | 97.43% | 91.96% | **1** |
| `alignedPairs.test.ts` | 97.43% | 93.75% | 0 |
| `notes.test.ts` | 97.18% | 92.65% | 0 |
| `pairing.test.ts` | 97.49% | 93.77% | 0 |

Deleting all 59 `pairing.test.ts` cases costs **0.54 statement points**, well
inside the margin. The cause is not a slack threshold: `App.test.tsx` mounts the
whole application, so `pairing.ts` and `notes.ts` are covered *twice* — once by
their unit suites and again as a side effect of the integration tests. Removing
one of the two leaves the other. `pairing.ts` still reported 83.58% statements
with its entire suite skipped.

**So state plainly what the aggregate half catches**: a new source file with no
test at all, the loss of a large area's tests, or a regression in a module only
its own suite reaches (`viewport.ts` at 103 statements is over the line;
`alignedPairs.ts` at 77 is not). It does **not** catch the deletion of a unit
suite whose module `App.test.tsx` also exercises. That is a real limit of a
whole-project percentage and no threshold *value* fixes it. The failure output,
from the `viewport.test.ts` run:

    ERROR: Coverage for lines (96.34%) does not meet global threshold (97%)
    ERROR: Coverage for functions (96.46%) does not meet global threshold (97%)
    ERROR: Coverage for statements (94.71%) does not meet global threshold (96%)
    ERROR: Coverage for branches (89.7%) does not meet global threshold (92%)

*(Those last three lines sat orphaned at the end of the next section until
2026-08-10, detached from the run that produced them. Rejoined here, unchanged.)*

### Why `minFiles` is 161, and was 59 for too long — four times now

The collapse to zero files is not the only failure a file count has to catch, and
picking the number for the collapse alone would have left the interesting one
through. **Deleting one `*` from the include glob is a one-character edit.**
The table is the 2026-09-19 run of such edits, by the whole-branch review of
style pass ③: each edit made, and `web/coverage/coverage-summary.json` read rather
than the text table. The same three rows were first run 2026-08-14 and
**re-run unchanged on 2026-09-11**, and the counts below are the ones the
2026-09-19 tree gave:

| `coverage.include` | files | vitest | at 50 | at 59 | at 101 | at 108 |
| ------------------ | ----- | ------ | :--: | :--: | :--: | :--: |
| `['nope/**/*.ts']` | 0 | `Unknown% ( 0/0 )` on all four metrics, **exit 0** | 1 | 1 | 1 | 1 |
| `['src/*.ts']` | 101 *(was 94, was 52)* | 97.64 / 93.89 / 99.14 / 99.29 — every threshold passed, **exit 0** | **0** | **0** | **0** | **1** |
| `['src/**/*.ts']` | 115 *(was 108, was 66)* | 97.78 / 94.15 / 99.19 / 99.33, unchanged | 0 | 0 | 0 | 0 |

**The middle row is the one that fixes the number, and it has now been the row
that showed the number had stopped working on four separate occasions.** One
deleted `*` drops all 14 files of `src/modules` — `annotations`, `borrow`,
`credits`, `direction`, `fit`, `help`, `layout`, `motion`, `prefetch`,
`readouts`, `registry`, `regroup`, `settings` and `zoom` — out of the gate
entirely, and **it costs less than half a point on every metric**. The aggregate
barely twitches, because it is an average over what remains and what left was
well covered. Nothing in the run is red. The per-file floor sees nothing either:
a file that is absent is a file no per-file check visits. Only a count can see
it.

At `minFiles: 50` the count did not, because the tree had grown from 57 files to
66 and taken the near miss from 44 to **52**, clear of the floor set for it. That
was re-derived to 59 on 2026-08-14. **At `minFiles: 59` the count did not either,
because the tree then grew from 66 to 108 and took the near miss to 94** — so 59
tolerated 49 files leaving the gate rather than the seven it was built for, and
the middle row above passed a second time, on 2026-09-11, printing *"94 files
(floor requires 59), all above the per-file floor"* while 13% of the gate's files
sat outside it. That second staleness is `docs/status.md`'s O98, and the
interval between the two was three and a half weeks.

**At `minFiles: 101` the count did not either, for the same reason a third
time.** Style pass ③'s reader work grew `web/src` from 108 to 115 (`TopBar.tsx`
and `readerTitle.ts`, plus unrelated growth on `main` since 2026-09-11), and took
the near miss from 94 to **101** — exactly the floor set for it, and `101 < 101`
is false, so the middle row above passed a third time, on 2026-09-19, printing
*"101 files (floor requires 101), all above the per-file floor"*. That third
staleness was found by the whole-branch review of style pass ③ (#165), and the
interval since O98 was just over a week.

**At `minFiles: 108` the count did not either, a fourth time.** By 2026-10-28
the clean report held 168 files and the near miss **154**, so 108 tolerated 60
files leaving the gate rather than seven, and the middle row passed a fourth
time, vitest green on all four thresholds and `coverage-floor` printing *"154
files (floor requires 108), all above the per-file floor"*. That fourth
staleness was found in review on the web tests tree's branch.

So 161 rather than 108: seven of margin over the 168 measured, which is enough
for a deliberate exclusion — the `exclude` list gives each file it names a
reason — and not so much that dropping a directory passes. At 161 the middle
row fails, *"lists 154 file(s) for web/src, fewer than the 161 this gate
requires"*, and the clean tree passes at *"168 files (floor requires 161)"*;
the right-hand columns above are the same proof at 2026-09-19's counts.

**161 is derived, not scaled.** Scaling an older floor by the tree's growth
leaves whatever room the ratio happens to give between the near miss and the
floor, a margin nobody measured. The measured derivation is the same arithmetic
as every time before: clean tree 168, near miss 154, and the fourteen between
them split seven and seven. That it lands on the same split as 2026-08-14,
2026-09-11 and 2026-09-19 is structural rather than lucky — the near miss *is*
`src/modules` leaving the gate, and that directory held 14 files then and holds
14 now, so the gap it opens has not widened with the tree, only the tree around
it has. `src/modules` is also the only subdirectory of `src` in the report, so
"drop a directory" has exactly one meaning here.

**A fixed count against a growing tree loosens on its own**, which is the one
thing the original derivation got wrong — it said "growth only ever moves the
count the safe way", and that is true of the count and false of the *gap* between
the count and the number under it. Re-run the three rows when web/src grows by
roughly ten files, and check the property ("the near miss still trips it") rather
than the reading ("the count is still above the floor"). Four times now the
count was above the floor at the moment the floor had stopped working, and the
third time took a more dangerous shape than the others: at 2026-08-14,
2026-09-11 and 2026-10-28 the near miss cleared the stale floor comfortably (52
against 50, 94 against 59, then 154 against 108), but at 2026-09-19 it landed
exactly on the stale floor (101 against 101) — one file's difference from
tripping it, and nothing about a green exit code says which side of that line a
run is on.
**If a deliberate exclusion ever does trip this, that is the check working**:
re-derive the number beside the exclusion rather than widening it on reflex.

### Why the Rust `minFiles` is 72, and a crate check holds the rest

The Rust report held 92 files at this derivation: `taiyaku-serve` 35,
`taiyaku-library` 27, `taiyaku-cli` 16, `taiyaku-core` 8, `taiyaku-read` 4 and
`taiyaku-wasm` 2. The near miss is the smallest crate leaving, which is
`taiyaku-wasm` (92 to 90). A count floor that catches it must sit at 91, one file
under the clean count, and one new file anywhere then moves the clean count to
93 and leaves the floor catching nothing: the drift the web section above
records four times. The old floor of 40 sat 52 files under the clean count
for the same reason and caught no crate.

So the count and the crate are checked separately. `scripts/coverage-floor.mjs`
requires at least one report file under every `members` entry of the root
`Cargo.toml` (read at run time, `dir/*` globs expanded), and names each crate
that has none. `minFiles` is 72, which keeps 20 files of room under the clean
count, as the original floor had (40 against 60), and now only has to catch a
collapse or a regex that swallows far more than it should.

Hand-applied on the clean report: the report with every `taiyaku-wasm` file
removed passed the old script (90 files against 40) and fails the crate check;
the report cut to 71 files with every crate still present fails the count.

### Why the Rust per-file floor exists

`--fail-under-lines` is workspace-aggregate, and an aggregate cannot see one
module go dark. Measured against the clean report on 2026-08-14, under the
floor of 93 that stood until 2026-11-12 — 7169 lines,
6735 covered, 93.95% — the arithmetic is: a module going entirely dark still
passes as long as it accounts for **67 covered lines or fewer**. That is 17 of
the 43 files; the other 26 now turn the aggregate red on their own.

| module | covered lines | workspace after it goes dark |
| ------ | -------------: | ---------------------------- |
| `taiyaku-core/src/lib.rs` | 63 | 93.07% |
| `taiyaku-serve/src/works.rs` | 70 | **92.97%** |

are the largest that gets away with it and the smallest that does not, and the
tail of the first group runs down through `progress.rs` at 19, `serve/truth.rs`
at 14 and `sample.rs` at 12. **Every one of the 17 trips the per-file floor**,
because a dark file reports 0% lines against a floor of 57.

**The margin under the threshold was 68 lines on that measurement**, and that is
worth stating in lines rather than points, because 0.95% sounds like room and 68
lines is not. A branch adding a module of 200 lines at 60% coverage turns this
step red. That is deliberate: the number stayed at 93 while what it measures
narrowed.

*Measured again 2026-08-17, after the library store and its review fixes: 9490
lines, 8834 covered, 93.09% over 53 files, and the margin was **8 lines**.* At 8
lines the smallest file in the report (`taiyaku-serve/src/progress.rs`, 11
covered lines) could not have gone dark without turning the aggregate red, so
the blind spot this whole section exists to describe was, for that one commit,
closed — an accident of the margin and not a property of the check, said at the
time to reopen the moment coverage rose.

*It rose, and it reopened. Measured at the head of the library-store branch:
9665 lines, 9053 covered, 93.67% over 54 files, and the margin **64 lines**,
with 20 of the 54 at or under it.* That is the state the rest of this section
describes: any one of those 20 could go entirely dark with the aggregate green.
Every figure in the rest of it is quoted from the 2026-08-14 report and is kept
as the derivation it is — the arithmetic is what the section is teaching, and it
does not change.

**The current figure is derived, and this is the only place it is written
down.** `scripts/coverage-floor.mjs` computes the margin — `covered - ceil(91%
of total)` — and the list of files at or under it from the report it already
walks, and prints both on every run, so the live answer is one `check-all.sh`
away and never needs re-deriving by hand. The paragraph above is a **dated
measurement**, which is a record rather than a claim about now; the three other
places that carried the same figures as present-tense facts — `docs/status.md`,
`scripts/check-all.sh` and `coverage-floor.mjs`'s own header — now point here and
at that printed line instead. Four hand-maintained copies of one measurement is
the drift this repository has already been bitten by twice, in this figure and
in `docs/status.md`'s test count, and the second of those is why
`scripts/status-test-count.mjs` exists (delta review M9).

The 91 that arithmetic depends on is mirrored into `coverage-floor.mjs` and
**checked against the `--fail-under-lines` in `check-all.sh` on every run**,
exiting 2 if the two ever disagree — a mirror nobody checks would just be a
fifth copy of the same problem.

**About five of those lines are noise, and the noise has a name.** Two runs of
the identical command on the identical tree gave 6735 and 6740 covered lines —
93.95% and 94.02%. The whole difference is `taiyaku-serve/src/cover.rs` lines
257-260, `Semaphore::acquire`'s `while *available == 0 { … wait … }`, which is
covered when two cover decodes actually collide on the permit and uncovered when
the scheduler does not overlap them. Every figure in this section is quoted from
the lower run, so the honest margin is **67 lines**. This is the one place the
Rust gate is not reproducible, and it is 0.07 points against a 0.95-point
margin. *(The semaphore has since moved to `taiyaku-serve/src/limit.rs`, with
O57 on 2026-10-12, where a password verify waits on it as well as a cover
decode. The two runs above are from before that.)*

The two-point rule was not re-applied on top of that, because its stated reason
above is v8 counting what a run loaded — a different and much larger
instability than four lines behind a mutex. While the floor was 93, this
paragraph named 92 as the number to fall back to if the gate started costing
honest branches their afternoon rather than catching untested ones. Neither
the rule nor that fallback set the 91 that stands now: it is the owner's
ruling, under "Why the Rust floor is 91, and the toolchain is pinned" below.

**This section read very differently before 2026-08-14, and no test changed.**
The report then held 19486 lines at 95.75–97.40%, because every inline
`#[cfg(test)] mod tests` counted its own executed lines as coverage of the file
it was testing. The blind spot was **413 covered lines** on the figures this
document was first written against and **857** by the time it was re-measured,
with 39 of 44 files inside it — `taiyaku-read/src/pages.rs` at 406 covered lines
could go entirely dark and land the workspace at 93.05%, green. Moving the test
modules into their own files took them out of the report (cargo-llvm-cov 0.8.7
excludes any source file whose basename contains `tests`), and the two
`test_support.rs` modules that survived that by spelling were then named in the
regex, so the same `pages.rs` regression now lands at 89.85% and fails. The
number in the gate did not move; what it measures did.

That is the division of labour, stated plainly: `--fail-under-lines` catches the
workspace sliding; it structurally cannot catch one module being switched off.
The floor is loose — it will not notice 95% becoming 80% — and it does not need
to be tight to catch the thing the aggregate cannot see at all.

**One implementation detail is recorded because it is exactly how a check gets
silently defeated.** On a collapsed report istanbul writes `"pct": "Unknown"` — a
**string**, not a number. Coerced for comparison that is `NaN`, and `NaN < floor`
is `false`, so a naive numeric comparison would have *passed* such a file rather
than failing it. `coverage-floor.mjs` therefore skips every non-number rather
than comparing it, and detects the istanbul format on `total.lines.total` — a
count, `0` on a collapsed report — rather than on `total.lines.pct`, which is the
field that turns into a string in precisely the case the gate exists for. The
first attempt sniffed `pct`, and it failed the collapsed report for the wrong
reason: not "this report is empty" but "this is not an istanbul summary".

### Why the Rust floor is 91, and the toolchain is pinned

**Rust 1.100.0 changed what a line's coverage counts, not what the tests run.**
Measured 2026-11-12 on one commit, `main` at `ce6ff154`, with the same tests and
the same commands on two toolchains:

| toolchain | lines | covered | lines covered |
| --------- | ----: | ------: | ------------: |
| 1.99.1 | 31158 | 29359 | 94.23% |
| 1.100.0 | 29822 | 27519 | 92.28% |

CI ran whatever `stable` was then, so the second reading failed
`--fail-under-lines 93` on every pull request.

The cause is upstream: rust-lang/rust#161517, "coverage: Switch over to hybrid
HIR-aware coverage spans" (<https://github.com/rust-lang/rust/pull/161517>),
milestone 1.100.0. A method name no longer gets a coverage region of its own,
so a line that ran, such as `crates/taiyaku-library/src/librarydoc.rs:310`,

    .map_err(|e| format!("reading work {work_id}: {e}"))?;

is credited only with its closure's regions and its `?`'s, and all of them are
0 on a run where the call succeeds. That line ran 609 times and reads uncovered.
Crediting lines like it back gives **94.21%**, so the drop is a change in what
is counted, not testing lost.

**The owner's rulings.** The floor moves from 93 to 91, which keeps about the
margin 93 had under 1.99.1. `rust-toolchain.toml` pins `channel = "1.100.0"`,
so a rustc release no longer reaches the gate on its own, and CI's
cargo-llvm-cov moves from 0.8.7 to 0.9.1, the version the local gate runs. The
`rust:1-trixie` image tag still floats; the pin decides the compiler whatever
the image ships (see "Toolchain note").

**Bumping the toolchain is a pull request of its own.** Measure the same commit
on both toolchains, with the same tests and the same commands, then move the
pin. Re-set the floor only if the counting changed, as it did here.
`scripts/check-all.sh` records the rustc it measures with beside
`target/llvm-cov-target`, in `target/llvm-cov-target.rustc`, and refuses to
measure over that folder while the record names another rustc, naming the
folder to delete and both versions; it deletes nothing itself. A folder with no
record is trusted, and a `cargo llvm-cov` run by hand is not recorded, so
measure the other toolchain in a folder of its own
(`CARGO_LLVM_COV_TARGET_DIR`). CI runs no such guard: its coverage build sits
in a fresh clone's `target/` or in a build-volume directory named for the pin,
and a channel that floats gets no build directory (see "Build volumes, and
what a run keeps").

## The other half: `scripts/coverage-floor.mjs`

**One script, and it runs in all three CI gates.** It is the per-file half of the web
gate *and* the per-file half of the Rust gate, and the whole of the iOS one — the
same file, invoked with different arguments: by `ci.yml`'s `web` job over
`web/coverage/coverage-summary.json`, by its `test` job over
`target/rust-coverage.json`, and by `ios.yml` over SwiftPM's report. The iOS
floors are under "The iOS gate" above, and so is the local gate for iOS-only code,
which has a script of its own.

An earlier draft of the section above rejected a per-file threshold "at the cost
of 57 numbers to maintain". That objection is right about per-file *values* and
wrong about per-file *floors*: **one floor per metric, applied to every file, is
one number per metric.** Five in total across web and Rust, each two points
below its metric's lowest honest figure on a clean tree, plus two file-count
minimums:

| format | metric | floor | derived from | lowest now (2026-09-12) |
| ------ | ------ | ----- | ------------ | ----------------------- |
| istanbul (web) | statements | 91 | `Labeller.tsx`, 91.85% | `Shell.tsx`, 92.85% |
| istanbul (web) | branches | 78 | `api.ts`, 79.41% | `Shell.tsx`, 81.25% |
| istanbul (web) | functions | 91 | `decode.ts`, 93.33% | `decode.ts`, 93.33% |
| istanbul (web) | lines | 92 | `api.ts`, 93.02% | `users.ts`, 95.00% |
| llvm-cov (Rust) | lines | 57 | `taiyaku-serve/src/lib.rs`, 74.48% | unchanged |

| format | files measured | `minFiles` |
| ------ | -------------: | ---------: |
| istanbul (web) | 169 | 161 |
| llvm-cov (Rust) | 92 | 72 |

**A fifth column, because the fourth stopped being true and nothing said so.**
The floors were derived from the fourth; the fifth is what a run measures today,
and the two came apart quietly. On 2026-09-12 the web **branches** margin here
was **0.78** — `Users.tsx` at 78.78% against a floor of 78, one uncovered branch
away from a red gate — having overtaken the statements margin that
`coverage-floor.mjs`'s own comment named as the one to watch. It was found by
re-deriving this table rather than by any run, which is the same failure mode
the aggregate rows above have had twice. O103's guard tests moved it to 3.25.

**The count is checked ahead of the floors, deliberately.** If the report
collapsed then every per-file finding under it is noise and the count is the real
story, so that failure is reported on its own and names the config to open first
— the `include`/`exclude` lists for the web format, the `--ignore-filename-regex`
for the Rust one, the package's `Package.swift` for SwiftPM's.

**Three report formats, detected by content rather than by filename**, since the path
is an argument and could be anything. istanbul is recognised on
`total.lines.total` and the other two on `data[0].files` being an array. LLVM
writes both of those, so their paths tell them apart: a file under
`Packages/TaiyakuKit/Sources/` makes a report SwiftPM's, and any other with a
`.swift` file in it is neither. A report matching none exits **2** rather than
passing, because a gate that cannot read its own input must not report green.
SwiftPM's adapter reads a file as the Rust one does. The web and Rust adapters
differ in exactly three places, and each difference is a measured property of the
tool rather than a style choice:

- **How to enumerate files** — istanbul keys the object by path with a `total`
  entry mixed in; llvm-cov nests them under `data[0].files`.
- **What an empty metric looks like.** istanbul writes `"pct": 100` for a metric
  with nothing in it on a populated report — `total.branchesTrue` is 0/0 on every
  run here — and the string `"Unknown"` on a collapsed one. llvm-cov writes `0`,
  not 100, for the same situation. Both were measured. So the web adapter skips
  every non-number and the Rust one skips every zero `count`; swapping the two
  rules would make one gate blind and the other all false alarms.
- **Which config a reader should open first** when the count check fires.

**One file rather than two, and the alternative it beat.** A sibling script was
the obvious other shape. This is one file because the checks are the same
idea each time — same floor comparison, same minimum, same thing to say on failure —
and only the adapter differs. Two files would have meant maintaining that
reasoning twice and leaving two chances to fix a hole in only one of them. The
cost is a `FORMATS` table a reader has to scan past to find the half they care
about.

Its job is not to be tight. It is to notice a module that stops being tested at
all, which is the one thing an aggregate provably cannot see. On the
`pairing.test.ts` regression that every aggregate threshold passed:

    coverage-floor: 3 file/metric pair(s) below the per-file floor:
      web/src/pairing.ts  statements 83.58% < 91%
      web/src/pairing.ts  functions 81.81% < 91%
      web/src/pairing.ts  lines 86.20% < 92%

and on a clean tree it says what it measured rather than only that it passed
(2026-09-12; it read `57 files (floor requires 50)` when this block was written,
and the two numbers moving apart is the whole of what "The other half"'s fifth
column is for):

    coverage-floor: 109 files (floor requires 101), all above the per-file floor — istanbul json-summary

**Why a script and not more configuration.** vitest cannot express both halves.
A glob entry in `coverage.thresholds` is aggregated over the files it matches —
`'src/**': { statements: 91 }` passed with `pairing.ts` at 83.58%, measured — and
`perFile` inside a glob entry is ignored, also measured. `perFile: true` at the
top level *does* apply per file, but then one number serves both roles, and the
aggregate bar of 96 is far above the lowest honest file, so a clean tree would
fail. Both forms were tried before this file was written. On the Rust side the
equivalent flag *does* exist — `--fail-under-file-lines` — and was rejected for
saying nothing when it fires; see "Proving the gate gates" above for that
measurement.

**What none of these checks can do.** Coverage counts execution, not
verification. Measured on this branch: adding a test that genuinely pinned new
behaviour — proven by deleting the code and watching the test fail — moved
statement coverage by **zero**, because a pre-existing test already executed the
same line while asserting nothing about it. Seven tests that could not fail were
found here, five of them by mutation rather than by reading; the gate would have
caught none of them. It stops coverage regressing. It cannot tell you the tests
underneath mean anything.

### Why component tests are in `jsdom` and not the browser project

`web/` has three vitest projects and the gate runs two of them. The `browser`
project needs a downloaded Chromium, and the `web` job has no cache to keep one
in, so it would be re-fetched on every run: "Build volumes, and what a run
keeps" lists that job among those with no volume.

The consequence is the deciding one, and it is about the gate's integrity rather
than about speed: **anything measured in the browser project is invisible to the
gate**, so a developer's local coverage number would sit above CI's and the two
gates would disagree about the same tree. A gate must measure what CI can
reproduce. Component tests therefore run in `jsdom`, which is cheap enough for
every push.

What `jsdom` structurally cannot see stays in the `browser` project and stays
outside the gate: it has no layout engine, so `getBoundingClientRect` returns
zeroes, and no real `HTMLImageElement.decode()` — the seam the whole page-turn
mechanism is built on. `check-all.sh` runs those tests locally and names them
as unmeasured when no Playwright browsers are installed. It looks for
Playwright's default cache directory alone (`~/Library/Caches/ms-playwright` on
macOS, `~/.cache/ms-playwright` elsewhere), so a cache holding Chromium without
WebKit and Firefox is not passed over: the run fails at their launch.

The `browser` project runs on macOS as well as on Linux. Chromium runs with
`--font-render-hinting=none` in both, so that Linux draws text at the widths
macOS does, and a box that only just holds its words there fails here too. Keys
and widths that differ between the two come from `web/tests/support/platform.ts`
and `gutter.ts`. On a Mac that draws scrollbars over the page, the cases about
the room the document keeps for its scrollbar are skipped, since it keeps none
(the notes, "The browser tests on macOS (2026-12-22)").

The three projects find their files in `web/tests/`, which mirrors `web/src/`,
and a file's suffix picks its project: `node` runs `*.test.ts`, `jsdom` runs
`*.test.tsx`, and `browser` runs `*.browser.test.tsx`, with
`*.scrollbars.browser.test.tsx` in a second Chromium launch that shows
scrollbars, and `*.spread.browser.test.tsx`, the two-page tests, in WebKit
and Firefox as well as the first Chromium launch (spec 2026-11-28 §8):
WebKit is the iPad's engine, and leaves a multicol box's end padding out of
what it scrolls, which only a run there sees at a book's end; Firefox is the
owner's desktop browser (O135), and has neither of the settings WebKit and
Chromium lay a vertical spread out by (spec 2026-11-28 §6.3), so there those
files check that a vertical book keeps one page (O644).
`bookLazyFigures.browser.test.tsx`, the paged book's lazily fetched figures
(O332), runs in WebKit and Firefox too, since each engine's own
`loading="lazy"` decides when a figure off the page is asked for. Only
Chromium has CDP, so those files take no taps from `tests/support/touch.ts`,
which drives it. A test file under
`src/` would match none of them and never run,
so `tests/srcHoldsNoTests.test.ts` fails while one is there, naming it.
Coverage measures `src/` alone, so nothing under `tests/` is counted as source.

The first launch's `--hide-scrollbars` hides a scrollbar but not a gutter
that `scrollbar-gutter: stable` keeps. Below 900 px the Series page keeps the
document's gutter while it draws its volume grid (O283), so at 390 px the
body there is 375 px wide while the root's `clientWidth` still reads 390, and
`Shell.browser.test.tsx` measures sideways scroll by the root's `scrollLeft`
at its far edge.

### The browser tests' own network

Chromium can fail the requests it has waiting, with `ERR_NETWORK_CHANGED`, when a
network interface or an address on the machine changes, and each Docker container
started or stopped changes some. A page does not ask again for a module that
failed, so a test file whose import was among them does not run: "Failed to fetch
dynamically imported module". Firefox and WebKit are not affected.

So on Linux `check-all.sh` runs the browser tests in a network namespace of their
own, with nothing in it but loopback (`unshare --net`, inside a user namespace, so
without root). Vite, the browsers and the tests are all inside it and talk over
`localhost`; a test that needed any other host would fail there. Where the system
does not allow one, as on macOS, they run on the machine's network, and a run red
with that message is worth checking against the system log for an interface that
came or went in the same second (the notes, "A module that did not load, and a
scroll undone by a font (2026-12-23)").

### A connection lost on macOS

On macOS Chromium now and then loses a test page's WebSocket to Vitest as it
connects, with `ERR_SOCKET_NOT_CONNECTED`. Vitest's client connects again after 2 s,
but the page goes on waiting for the first connection, and after 60 s the whole run
ends with "Cannot connect to the server in 60 seconds" and the files not yet started
never run. `web/vitestReconnect.ts` mends that client as Vite serves it to the
`browser` project, so the page follows the connection that replaces a lost one.

`web/tests/vitestReconnect.test.ts` runs the client as installed. It fails where a
new Vitest has changed that code, or has mended it: then change the plugin, or drop
it (the notes, "A lost connection that ended the whole run (O1018, 2026-12-26)").

### Stability guards and the browser probe

Because CI runs `node` and `jsdom` without Playwright, visual stability checks
split across two halves (the spec `2026-12-17-web-flash-prevention-design.md`
§5.1–§5.2):

- **The `node` CI half: `web/tests/steadyGuards.test.ts`** loads `web/src/**/*.tsx`
  and `web/tests/**/*.{ts,tsx}` as raw text via `import.meta.glob`, strips
  comments while preserving strings, template literals, regexes, and escapes,
  and enforces four structural rules on every push:
  1. **Store-managed page reads:** parses `web/src/pageReads.ts` to find every
     client reader wrapped inside `read(...)`, and fails if any of the 11 route
     screens or `Shell.tsx` imports one (named, aliased, or via namespace) or
     calls bare `fetch(` directly (`ALLOWED_DIRECT_READS` is empty).
  2. **Gated wait copy:** fails on any `Loading…` literal outside
     `settingsLayout.tsx`'s `PageLoading`, `WaitWords.tsx`,
     `VolumeBoundaryBanner.tsx`, and the `NotePanel.tsx` allowlist entry.
  3. **Centralised act toggling:** fails on raw `IS_REACT_ACT_ENVIRONMENT`
     assignments anywhere under `web/tests/` outside
     `web/tests/support/browser-setup.ts`, `web/tests/support/act.ts`,
     `web/tests/support/act.test.tsx`, and `web/tests/steadyGuards.test.ts`;
     callers use `withoutAct` (`tests/support/act.ts`) or `byHand`
     (`tests/support/byHand.ts`).
  4. **Explicit lazy chunk grounds:** fails on any `chunk(...)` call in
     `web/src/routeChunks.ts` without all three explicit arguments so every
     lazy screen provides a `Ground` component from `web/src/routeGrounds.tsx`
     before its chunk lands.
- **The local Chromium probe: `web/tests/support/steady.ts`** drives real
  renders outside `act()` via `withoutAct` while sampling frames (`rAF` or
  `motion.ts`'s `eachFrame`), optional DOM mutations (`wait.ts`'s `watchDrawn`),
  and Chromium's `PerformanceObserver` (`layout-shift`) until settled
  (`whileSettling`, `watchFrames`, `observeLayoutShifts`), checked by
  `expectNoLayoutShift`, `expectNoIntermediate`, and `expectMovesAtMost`.
  Vitest Browser Mode runs inside an iframe where Chromium reports
  `hadRecentInput: false` on `layout-shift` entries even after user clicks, so
  tests measuring intentional click-induced insertions pass `observeShifts: false`
  or begin observing after the click. `web/tests/routeStability.browser.test.tsx`
  drives this probe parametrically across all 12 top-level shell routes
  (checked for completeness against `docs/contracts/document-routes.json` plus
  `/about/licence`),
  verifying chunk-held grounds and `<= 0.5 px` header/nav geometry swaps on all
  5 lazy shell routes, fast (`< 200 ms`) and slow (`> 200 ms`) first visits with
  held cover images (`servedImages`) and delayed `/config/rules` previews
  (`CLS <= 0.001`), warm `reads.ts` revisits (`CLS === 0`), and `Proposals`
  filter switches without `EmptyState`, `Loading…`, or zero-count flashes.

### The document-routes contract

`docs/contracts/document-routes.json` is the single inventory of all 11 SSR
shell routes (`ssr`) and the 10 routes left to the SPA (`clientOnly`). Four
places enforce or consume it so the renderer bundle, client router, browser
probe, and Rust server cannot drift apart:

- **`web/scripts/build-renderer.mjs`** reads `ssr` entries to build
  `routeEntries`, emitting `dist-renderer/pair.json` (protocol `version: 3`)
  with a CSS list for each route ID.
- **`web/tests/contracts.test.ts`** validates the contract's schema and
  uniqueness, checks exact parity between `ssr` + `clientOnly` and the routes
  declared in `Routes.tsx` (`PAGE_ROUTES`, `READER_ROUTES`), `config.ts`
  (`TABS`), and `Config.tsx` (`<Routes>`), verifies
  `routeStability.browser.test.tsx` covers every `ssr` route plus
  `/about/licence`, and checks every `ssr` `page` is present in
  `documentStart.ts` and mapped to its lazy chunk loader in `routeChunks.ts`'s
  `preloadDocumentRoute` (`web/tests/renderWorker.test.ts` and
  `web/tests/routeStability.browser.test.tsx` also assert against the contract
  directly).
- **`crates/taiyaku-serve/src/web_renderer/tests.rs`** embeds the contract in
  `routes_match_document_routes_contract` (asserting `ROUTES` matches every
  `ssr[*].id` in order) and in `requires_css_metadata_for_each_route`
  (removing each `ssr[*].id` from `pair.json`'s `css` map and asserting
  `Pair::discover` rejects it).
- **`crates/taiyaku-serve/src/document/tests.rs`** embeds the contract in
  `document_routes_match_contract` (asserting `DocumentRoute::from_uri`,
  `css_route()`, and `is_admin_only()` match every `ssr` entry and return
  `None` for every `clientOnly` entry) and drives
  `all_admin_only_routes_fall_back_for_readers_and_device_credentials` over
  every `adminOnly` entry.

## The one documentation claim a gate can check

`docs/status.md` opens "What is built" with "Five crates, N tests", and repeats
N once more a few lines below. Nothing derived either figure, and both went
stale on **two consecutive branches in one day**: 639 stated against 656
actual, then 656 against 658. Both were caught by hand, and only because
someone happened to check.

That is the fourth place this repository has logged the same failure. The
open-items preamble's count word drifted three times by its own italic
admission; the cache-root design's §6 miscounted its documentation sites, and
its §7 the tests it shipped — the latter in the section immediately below the
one recording count drift as the recurring problem. The conclusion those
entries reached is that **a per-site list is checkable and a count is not**.
This gate is the exception that proves the shape of it: this particular count
*is* mechanically derivable, so it is derived instead of remembered.

`scripts/status-test-count.mjs` reads a static enumeration of the workspace's
tests and compares it against both stated figures, naming the file, the line
and both numbers when they disagree. It runs in the `test` job after the
coverage floor, and in `scripts/check-all.sh` at the same point.

**It reads the run three steps above it**, rather than running anything.
`.config/nextest.toml` sets `junit.path`, so `cargo llvm-cov nextest` writes
`target/nextest/default/junit.xml` on its way past, and this step is one `node`
process over an XML file. The marginal cost is approximately zero.

**It cost 14.3 seconds a push until 2026-08-11, and the reasoning that got it
there is the part worth keeping.** The first version shelled out to `cargo
nextest list --message-format json` for a *static enumeration*, on the argument
that a list is more robust than a run: it reads no environment, runs nothing,
and cannot be perturbed by a failing suite. That argument is true. It was also
not worth 14.3 seconds — `cargo llvm-cov nextest` builds with coverage
instrumentation, so a plain `nextest list` could not reuse those artifacts and
rebuilt the entire workspace. Observed on run 224: `coverage-floor` finished at
16:46:13.74 and the count printed at 16:46:28.00, **14.3 s of a 46.3 s job, 31%
of this job's wall clock**, to check one number in one sentence.

The three objections that justified the expensive version do not survive being
looked at:

- *"A run has two output formats."* In CI there is only ever one. The fallback
  to plain `cargo test` exists only in `check-all.sh`, on a machine missing
  `cargo-nextest`, and that branch now skips this check the same way it already
  skips the per-file coverage floor.
- *"A run's totals move with the environment."* Both callers run the suite with
  `TAIYAKU_CORPUS` removed, deliberately and for unrelated reasons, and CI has
  no corpus at all. The variable cannot reach it.
- *"A run's totals move when something fails."* True, and now **handled** rather
  than avoided: the script refuses to compare when the report shows a failure or
  an error, and says so. A red suite gets one clear message about the failing
  tests instead of a second confusing one about documentation.

Sharing the instrumented artifacts was tried before the design changed, and does
not work: `cargo llvm-cov nextest list` is parsed by llvm-cov as `nextest run`
with `list` as a test *filter*, not as the `list` subcommand, and fails on
`--message-format json`. Reordering the two steps does not help either —
whichever runs first pays the uninstrumented build. That dead end is what made
the cost unavoidable *given the approach*, which is what forced the approach to
change.

**Proved by regression, six ways**, in the discipline the coverage gates
established. A stale figure in `status.md` exits 1 naming the line. A test added
without touching the docs exits 1 naming *both* lines — 659 against 658. A claim
reworded out of existence exits **2**, not 0, because a gate that can no longer
find what it measures must say so rather than pass. A report of a run with
failures in it exits 2 and names the failures rather than the documentation. A
report with zero tests exits 2, the same collapse `minFiles` exists to catch on
the coverage side. A report of the wrong shape exits 2.

**What it does not check, and why.** The same paragraph says "Thirteen of the N
are standing checks gated on `TAIYAKU_CORPUS` — ten in
`crates/taiyaku-cli/src/corpus.rs` and three in
`crates/taiyaku-serve/src/corpus.rs`". All three figures are correct, verified
by hand against the same enumeration: 16 tests are named `corpus::…`, of which
3 are `corpus::tests::…` — unit tests *of* the corpus-path helper rather than
standing checks. 16 − 3 = 13, split 10 and 3 exactly as stated. It is not
gated because the only rule separating the two populations is a name prefix,
and a gate resting on a naming convention starts lying the first time someone
nests a module differently. A check that is subtly wrong is worse than none,
because it is believed.

**And one figure it must never touch.** `status.md` carries a third test
count — "nothing slower than 0.75 s in 639 tests" — inside O39's record. That
is a dated measurement, not a live claim: it says what was true when the
slowest test was bisected. The two live sites are matched on their surrounding
prose for exactly this reason; a looser "a number near the word tests" pattern
would sweep the historical one in and demand it be falsified on every branch.

## The comment guard

**A comment holds the why**: the reason, the invariant, what breaks if the code
changes. That is the user's rule of 2026-10-17. History (what the code used to
do, how a defect was found, a pull request's story) and measurements go to the
docs or are dropped, and a comment may point at a notes section or an O-number.
Trimming the comments that break the rule is a clean-up; this gate keeps them
from growing back.

`scripts/check-comments.mjs` runs last in the `changes` job, and in
`scripts/check-all.sh` after the test count. Each run is preceded by
`--self-test`, which runs the lexer and all three rules over fixed cases, and
reads a diff from a scratch repository it makes under the temp directory. It
needs node and git and nothing else, so `check-all.sh` runs it whether or not
the coverage tools are installed. In CI it is the `changes` job's last step, so
a step that fails before it skips it.

**It lexes before it judges.** Each source file (`.rs`, `.ts`, `.tsx`, `.mjs`,
`.js`, `.css`, `.sh`, `.toml`, the YAML under `.forgejo/`, and the
`Dockerfile`) is split into comment, string and code, so a `//` inside a
string or a URL is not a comment (JSX text aside: see "What it does not
see"). It handles Rust's nested block comments, raw strings and lifetimes,
TypeScript's template literals, regex literals and JSX `{/* */}`, and TOML's
multi-line strings. A line is a comment line when everything on it that is
not whitespace is comment. In shell, YAML and the `Dockerfile` only a
whole-line `#` is a comment: a trailing one may sit inside a string or a
`${#var}`, and reading it as code errs to the safe side (Docker itself reads
a `#` as a comment only at a line's start). TOML is read the same way, a
trailing `#` as code, except that a line inside a multi-line string (one
opened by `"""` or `'''`) is string even when it opens with `#`. Python, SQL,
JSON, Markdown and other YAML are not read.

### The three rules

1. **History markers.** A comment on a line the branch adds fails when it
   holds any of these:
   - an ISO date, unless it is part of a file name
     (`2026-10-28-loading-library-design.md`), comes before a `§` (a pointer at
     a notes section, `spec 2026-09-17 §7.2`), or follows `ruling` (`the
     user's ruling of 2026-10-27`, or `rulings of`);
   - a 7–40-character lowercase hex run holding a digit and a letter (a commit);
   - `#` and digits (a pull request), unless a backtick or `&` sits right
     before the `#` (`` `#808080` `` is a colour, `&#123;` an HTML entity), or
     the file is CSS, where `#000` in a comment is a colour;
   - `PR` as a word, `previously`, `originally`, `formerly`, `was tried` or
     `were tried`, `before` followed by `this` or `the` and then `fix` or
     `change`, and `~~`, except on a line whose comment text opens with three
     or more tildes (a fence line) once a leading delimiter followed by
     whitespace is taken off: `/// ~~~` is skipped, `///~~~` is not;
   - `used to`, unless it follows `is`, `are`, `was`, `were`, `be`, `been`,
     `being`, `get`, `gets` or `got` ("is used to sort" is not history).

   Each pattern reads the line's comment text between the comment text of the
   lines just above and below it (a code line's trailing comment included), so
   a pointer that wraps (`spec 2026-09-17` at a line's end with `§7.2` on the
   next, or `rulings of` above its date) is still seen as one. Only a hit that
   starts on the added line fails it.

   O-numbers (`O148`) and `no longer` are allowed: the first points at the
   ledger, and the second usually states an invariant.
2. **The block cap.** A block is a maximal run of whole-line comments, and a
   blank line inside a block comment continues it. A line is counted when it
   holds text: one that is only a delimiter (`/**`, `*/`, `/*`, or a bare `//`
   or `///`) is not, so every comment style gets 8 lines of text. A block
   fails when it has more than **8** counted lines and the branch grew it: the
   counted comment lines added inside it outnumber the counted comment lines
   removed by the hunks that touch it. A new 9-line block fails. Trimming a
   20-line block to 12, or editing one of its lines, passes; adding a line to
   it fails.
3. **The comment share.** For each area (the six crates, `web/src`,
   `web/tests`, `site` and `scripts`) the share is comment lines ÷ (comment lines +
   code lines), with blank lines counting as neither, compared with
   `scripts/comment-budget.json` at its 4 decimals. A share above its budget
   fails. A share more than 0.0050 below it fails too, as stale, when the
   branch has fewer comment lines in that area than its base had, so a
   trimming branch locks its gain in rather than leaving room to grow back
   into. A share that fell only because the branch added more code than
   comments passes. A crate with no budget fails until it has one, as does
   `web/src`, `web/tests`, `site` or `scripts` left out of the budget, and so does a
   budget area with no lines under it.

### What is exempt

- **Existing comments, from rules 1 and 2.** Both read only the lines a branch
  adds. A line whose comment text the diff also removes somewhere is carried,
  not added: a moved function, a re-indented block, or an edit to the code
  beside an old trailing comment brings nothing new. For the block cap, only
  a removed line the cap counted carries, so a header line moved into a block
  grows it. Rule 3 sees every comment, but against a budget written from the
  tree as it stood.
- **From the block cap's count:** in a doc comment (Rust's `///`, `//!`,
  `/** */` and `/*! */`, TypeScript's `/** */`), fenced code (a Rust doctest)
  between two fence lines, and an `# Errors`, `# Panics`, `# Safety` or
  `# Examples` section, up to the next heading; Rust `//!` module docs; and a
  file's leading header. The header is the file's first block, when only a
  shebang and blank lines come before it. In Rust, TypeScript and JavaScript a
  blank line or an import (`import`, `export {` or `export *`, `use` or `mod`
  with or without `pub`, `extern crate`, an inner attribute) must come after
  it, since a block that runs straight into an item is that item's doc, and
  counts. In shell, workflow YAML, TOML, a Dockerfile and CSS the first block
  is the header whatever follows it. A block made only of these passes at any
  length. A fence that never closes exempts nothing.
- **Strings.** A marker in a string is code, which is how the gate's own
  self-test can spell out every marker it checks.

### Raising a budget, deliberately

Rule 3's message gives the exact `"area": value` to write. A branch whose new
comments earn their place raises its area's budget **in the same diff**, where
a reviewer reads the new value beside the comments that needed it. A branch
that trims writes the lower value the stale message gives. A budget is never
raised to leave room for later.

Two trimming branches can each stay inside the 0.0050 margin and together pass
it. A pull request's run sees only its own branch, so the second to land can
pass there and fail as stale on `main`'s push run; writing the value its
message gives clears it.

Rules 1 and 2 have no budget and no allow-list. A comment they fail is
rewritten: the history goes to the docs or the pull request's description, and
the comment keeps the reason, or points at the O-number that records it.

### How the base is chosen

Rules 1 and 2 diff the working tree against the branch's merge base with
`git diff -U0 --find-renames`, and read every untracked file as wholly added,
so they see the same files rule 3 does. Rule 3's stale arm reads the base's
tree too, for the comment lines each area had there.

- **Locally**, the base is the merge base of HEAD and `origin/main`, which is
  how `check-all.sh` runs it.
- **In CI**, the checkout is a `--depth 1` fetch with no history, so the job's
  `Find the base` step deepens it first. Whenever the run has a target branch
  (`FORGEJO_BASE_REF`, which a pull request's run has), it fetches that branch
  and the pull request's ref at depth 50, then 500, then 5,000, stopping once
  `git merge-base` resolves, and passes `--base refs/remotes/origin/<target>`.
  On a push to `main`, the weekly schedule or a dispatch it deepens the
  checkout by one commit and passes `--base HEAD^`, so a push judges the
  commit it lands. `--deepen 1` counts from the commit checked out, so a push
  that lands on `main` while the job runs cannot leave `HEAD^` missing, as a
  fresh `--depth 2` fetch of the moved branch would. Any other event, or a
  pull request's run without a `FORGEJO_BASE_REF`, fails the step, rather than
  judge one commit of a longer branch.
- **With no base, the gate exits 2**, never 0. An unknown revision, an empty
  `--base`, or a shallow clone too short to reach the merge base each stops it
  with a message naming what is missing, because a diff against nothing would
  pass every comment unread.

A rule failure exits 1; exit 2 is a gate that cannot judge, for want of a
base or a readable budget.

### What it does not see

- JSX text is lexed as code. An apostrophe, a quote or a `//` in it can
  mislabel the rest of that line, and only that line. A backtick reaches
  further: it opens a template literal that runs to the next backtick, and
  every comment line between reads as string, unseen by rules 1 and 2. A
  `/*` likewise runs to the next `*/`, reading the code between as comment.
  Write either as an expression in braces (`` {'`'} ``) instead.
- A trailing `#` comment in shell, YAML or TOML (`true # see #212`) is read as
  code, so rules 1 and 2 never judge it.
- A whole-line `#` inside a shell heredoc reads as a comment.
- Two old blocks joined by deleting the code between them make one longer
  block, but no added comment line grew it, so it passes. So does a block
  moved from elsewhere to sit against another: its lines are carried.
- A blank line ends a block, so two paragraphs of 8 `//` lines with a blank
  line between them pass. Joining them would fail separate comments that
  happen to sit a blank line apart.
- History told in words the patterns do not list, and a pull request number
  in a CSS comment. The list was tuned on the tree: a pattern more than one in
  five of whose hits in a sample were legitimate comments was narrowed or
  dropped. Most of the past-tense verbs went that way, since in this app a
  file or a library that was added, removed, moved or renamed is an event the
  code handles; only `was tried` and `were tried` stay.

## The names-and-paths check

`scripts/check-names-and-paths.mjs` looks for names from a local list, real home
paths and tailnet hosts in the files, the commits and the pull requests' text,
which becomes the commit message on `main`. It runs in `names-and-paths.yml` and in
`scripts/check-all.sh` after the comment guard. Both run the scripts' own tests
first.

**The list of names is a secret.** Don't commit it, or hashes of its entries,
which can be matched against a list of guesses. CI reads it from the forge secret
`NAME_LIST`, and a local run from the file that `TAIYAKU_NAME_LIST` points at. No
output quotes a match, since a log would spread it. A line gives the place, the
kind of hit and, where the name has one, the text to write instead.

**A check that could not look fails**, with exit 2 where a hit exits 1: a missing or
malformed list, no answer from the forge, or a clone that lacks a commit it needs. A
pull request from a fork gets no secrets, so it always fails this way. Its branch
has to be pushed to this repository to be checked.

### What each run reads

- **A pull request:** its title and description, as the forge's API gives them when
  the run starts; the message, author, committer and changed files of every commit
  since the merge base; and every file at its head. File paths are read too, and
  of a submodule only its path.
- **A push to `main`:** the pushed commits and every file at the new tip, or the
  files alone after a forced push.
- **The local gate:** the commits since the merge base with `origin/main`, and the
  tracked files as they are on disk. Without `TAIYAKU_NAME_LIST` it applies the
  fixed rules alone and lists the names under `NOT MEASURED`. A variable that names
  a file it cannot read fails the gate.
- **A draft:** `node scripts/check-names-and-paths.mjs --text <file>` reads one file,
  such as a description before it is posted. It needs `TAIYAKU_NAME_LIST` set and
  exits 2 without it, unless `--fixed-only` asks for the fixed rules alone.

The job fetches the full history, where the `changes` job deepens a shallow clone
until it finds a merge base. A branch that merged an older one reaches back past
that point, and the scan refuses a clone that was cut off inside its range.

### The fixed rules

Two rules need no list, and are in `scripts/name-match.mjs`:

- a home path, unless its user is one of `PLACEHOLDERS`, such as `alice`, which
  stand for anyone. It has three forms:
  - `/home/<user>` or `/Users/<user>` at the start of a path, or under a directory
    that holds homes: `/var/home`, `/export/home`, `/mnt/<drive>/Users`,
    `/<drive>/Users` with a drive of one letter, `/Volumes/<disk>/Users` or
    `/System/Volumes/Data/Users`. The path may stand straight after a compiler flag
    of one letter, as in `-I/home/<user>/include`;
  - `C:\Users\<user>`, in any case and with any number of backslashes;
  - `-home-<user>` or `-Users-<user>`, which starts the name of an agent's project
    directory;
- a tailnet host, `*.ts.net`.

**A `home` directory further down a path or a URL is ordinary text**, as in
`web/src/home/List.tsx`, and nothing in the name list can allow a home path. So
the first form, a flag before it included, does not count straight after a letter, a
digit, `.`, `_` or `~`. A hyphen may stand before the path, as in
`${DIR:-/home/<user>}`, but not before the flag. The third form does not count after a
letter, a digit or a hyphen, which lets `take-home-pay` and a CSS variable such as
`--home-grid` pass.

**There is no rule for private address ranges.** The tests of proxy trust and of
address classification need example addresses in them, so a rule would fail ordinary
text. A real address goes on the list by value.

### Reading a failure

- **`commit <sha>, …`**: rewrite that commit and force-push. A later commit that
  takes the text out does not clear the check, which reads every commit since the
  merge base.
- **`the file with object <sha>`**: the file's path holds a hit itself, so it is not
  printed. `git ls-tree -r <commit>` lists the id of each file's object beside its
  path, so search its output for the id. Where the line names no commit, use `HEAD`,
  or `git ls-files -s` for a local run.
- **`PR title` or `PR description`**: edit it, which starts a new run.
- **A commit that merges the target branch in**: the target's files are reported
  under the merge, though the branch did not write them. Rebase on the target
  instead, as `AGENTS.md` asks.
- **A path with no commit**: the branch did not bring the text in; it is already on
  the target branch, and is fixed there. The check stays red until the branch is
  rebased on that fix, since it reads the files at the branch's own head. In a local
  run it can also be an edit that is not committed yet.

### Keeping the list in step

The list is built from local files. After a change to one:

```bash
node scripts/name-list.mjs build --table <table> --allowed <allowed> --extras <extras> --out <list>
TAIYAKU_NAME_LIST=<list> node scripts/check-names-and-paths.mjs   # in an up-to-date checkout of main
node scripts/name-list.mjs push <list>                            # with FORGE_URL, FORGEJO_REPOSITORY and FORGEJO_TOKEN set
```

The scan comes before the upload because a new name that `main` already holds would
fail every open pull request. Ordinary text that a name matches gets a row in the
allowed file, with a reason. Such a row works for a `loose` name only: `build`
drops one whose name is `exact`, and does not say so. `push` prints the list's
digest and its counts, and so does a CI run whose scan finishes, with hits or
without; `node scripts/name-list.mjs digest <list>` prints the same line for the
local file, so a stale copy on the forge shows.

### What it cannot do

- Stop a hit before it is pushed. Only the local gate can.
- Find a name or an ID that is not on the list.
- Find a name of five letters and digits or fewer inside a longer word, since
  ordinary words hold such short runs by chance.
- Find a home path written straight after a longer flag, a host or another word, as in
  `-isystem/home/<user>`, `ssh://host/home/<user>` or the `a/home/<user>` of
  `git diff --no-index`, or under a directory of homes not named above. Nor does it
  find `C:/users/<user>`, in lower case with forward slashes, or an agent's directory
  for other homes: `C--Users-<user>-`, `-mnt-c-Users-<user>-`, `-var-home-<user>-`.
- Read a branch's name.
- Read the forge's comments and reviews, or history from before the merge base.
- Stop someone with push access who sets out to read the secret, since they can
  change the workflow.
- Find an `exact` name, a home path or a tailnet host inside a UTF-16 file, or any
  text inside compressed data, such as a PNG or an archive.
- See, in a local run, commits that the clone's `.git/info/grafts` file hides.

## Formatting, and the tool that checks it

Until 2026-08-07 the TypeScript half had **no formatting check at all**, which
was measured rather than assumed: a deliberately mangled exported function
(`(   a:number,b:number ):number{`) passed `oxlint`, `tsc -b` and all 414 tests.
The Rust half has always been checked — `cargo fmt --all -- --check` exits 1 on
mangled Rust, also measured — so the gap was one-sided and nothing said so.

`biome` now covers both halves of the `web` job's first step: `pnpm -C web run
lint` is `biome check ./src ./tests`, which is formatting *and* lint in one
command, so the CI step needed no change. `oxlint` is gone, along with
`.oxlintrc.json`.

**The config file is `biome.jsonc`, and the extension is load-bearing.** A
`biome.json` containing comments is silently discarded — biome falls back to its
own defaults (tabs, double quotes, semicolons) and emits **no warning and no
error**. That was measured here the expensive way: the first version of this
config was `biome.json` with its rationale in comments, and every run used
defaults while appearing to work. The A/B is clean — same file, comments
stripped, config applied. Since the rationale is the point of the file, the file
is `.jsonc`.

**Four rules are off**, listed with their sites in `biome.jsonc` itself. The
branch that adopted biome swapped one tool for another and deliberately did not
change what is enforced; each of the four is a rule `oxlint` never applied, so
turning it on would have been a second claim inside a tooling commit. Three of
them stay open questions about taste, and the fourth does not.

**`noArrayIndexKey` is the one that must stay off**, and it is worth knowing
why, because the branch that turned it off originally recorded the opposite —
"the one worth returning to", a possible defect wanting investigation. It was
investigated, and the index key at `App.tsx`'s scroll mode is the *mechanism*
rather than an oversight. Reconciling by position is what keeps `decode.ts`'s
gate alive across a page turn; a key derived from the slot remounts `PageView`
whenever slots shift, and a freshly-mounted `PageView` has nothing decoded.
`renderGroup` says so where it happens, and "The flicker, before and after" in
the project notes measured it: **3 of 79 animation-frame samples landed mid-load
without the gate, 0 of 83 with it.** So the rule's fix would undo a measured
improvement.

The rule's own premise fails here too. Its bug needs state that survives a
shift onto the wrong item, and nothing under that key has any: the wrapper
`<div>` holds none, `PageView` resets from `[src, buffered]`, and
`PageAnnotations` re-measures from `[match]` — and that component's own doc
comment already reasons about this key by name. The one visible consequence of
a `skip` toggle in scroll mode is a reused `PageView` showing the previous page
until the new one decodes, which is the designed no-blank-frame behaviour.

Read from the code and the measurements it cites; nobody has driven a browser,
toggled `skip` in scroll mode and watched. That is the limit of the claim.

**One rule is on by name because biome does not enable it and `oxlint` did.**
`.oxlintrc.json` named two rules: `react/rules-of-hooks`, whose biome
counterpart `correctness/useHookAtTopLevel` is on by default, and
`react/only-export-components`, whose counterpart
`style/useComponentExportOnlyModules` is **not** in the recommended set. Both
were checked by probe rather than by reading a list — a file exporting a
component beside a pure function drew nothing until the rule was named. Left at
biome's default it would have dropped coverage on the branch whose whole claim
was that coverage did not change. `tiles.ts` exists because of this rule.

**Two rules are on with inline suppressions carrying their reasons.**
`correctness/useExhaustiveDependencies` is the descendant of the rule `oxlint`
was enforcing, and it carries **11** suppressions. *This said four until
2026-08-10 and nobody revisited it, while this branch's extractions moved
effects into files of their own and added most of the rest.* Seven of the 11
say the same thing: the flagged dependencies are *triggers* rather than closure
reads, and biome's own suggestion — remove them — would leave scroll mode never
following the reader, the filmstrip centring once, and a reopened note never
refocusing. The other four each carry a different reason, which is the argument
for reading them rather than counting them: two in `PageView.tsx` (one
dependency the effect itself sets, where obeying the rule would tear down an
in-flight decode and restart it the moment it settles; one a parent's fresh
closure, where obeying it would fire the effect every render), one in `App.tsx`
where `session` is reached through `setSession`'s updater rather than closed
over, and one in `hooks.test.tsx` where subscribing exactly once is the subject
of the test.
`suspicious/noTsIgnore` is suppressed at file level in `resolver.ts`, where
biome's suggested fix (`@ts-expect-error`) would break the build in exactly the
state the section below describes.

### `cargo fmt` manufactures whitespace on the Rust side, and nothing in the gate can catch it

Found on the library scanner branch, on five strings, three of them messages a
person actually reads. A `format!`/`assert!` argument continued across lines
with a trailing `\` — the idiom every long message in this codebase uses to
stay under the line-length `cargo fmt --check` itself enforces — carries the
next line's leading indentation as literal content unless that indentation is
stripped by hand before the backslash. Merging two such lines, or reflowing
one that already fit, is easy to get wrong in exactly the direction `cargo
fmt` cannot see: it re-wraps the *code* around a string literal's width but
never looks *inside* one, so a run of stripped-then-restored spaces baked into
the middle of a message survives every `cargo fmt --all -- --check` this
repository runs, silently, because there is nothing there for it to disagree
with.

**No line-count or diff check catches this either.** The bug is bytes inside
a string that was always going to pass `rustfmt`'s own formatting rules; only
running the string — printing the message, or asserting on it in a test —
shows the extra space. This is the reason `watch/tests.rs`'s
`the_report_names_the_shortfall_when_the_directory_count_exceeds_the_watch_ceiling`
asserts the exact string produced by `report_line_against` rather than
`.contains()` fragments of it: a `.contains()` check on either side of an
extra space would still pass. Any multi-line message added or edited on this
branch was checked the same way — by calling the function and reading what it
actually produced, not by reading the source and trusting `cargo fmt` to have
left it alone.

## The `web` job

`web` runs on `node:26-trixie`, not one of the dual-toolchain images below,
and that is the point. Everything the job tests is pure TypeScript: the
reading model sits behind a `Resolver` interface, and only `resolver.ts`
imports `taiyaku-wasm` **as a value**. The one test that loads `resolver.ts`,
`resolver.test.ts`, mocks `taiyaku-wasm` before it does, and the tests that
would reach it through `App.tsx` mock `resolver.ts` or `App.tsx` itself, so
`vitest` never loads the binding. `reading.ts` and `fixtures.ts` import only
`resolver.ts`'s *types* (`import type`), which is enough for `typecheck` to
need the file but not enough to need the value it wraps. Building the binding
here would still mean adding a dual-toolchain image or a `cargo install
wasm-pack` compile to a job that otherwise needs neither — the `wasm` job
below does that work instead, once, in a container that already has Rust.

**What that leaves ungated, stated rather than glossed:** because
`resolver.ts`'s `taiyaku-wasm` import cannot resolve in this job (see below),
`typecheck` checks that file against no real types at all here, so a call in
`wasmResolver` that no longer matches the generated `.d.ts` (a renamed method,
a changed argument) goes green in `web` regardless of what `wasm` catches.
Both modes of `scripts/check-all.sh` cover it, by rebuilding the package before
web's typecheck, but nothing makes anyone run the script; see "What to run before
a push". A mismatch that slips past it first fails in the image build, on `main`.

**Node 26 is Current, not LTS, and that was chosen rather than defaulted into.**
Per `nodejs/Release`'s own schedule, 26 goes LTS on 2026-10-28 and reaches EOL
on 2029-04-30; 24 has been Active LTS since 2025-10-28. Taking 26 means some
weeks on a Current release, bought against local and CI staying close — this
development machine runs 26.7.0, and skew between a developer's node and the
gate's is the kind of gap that hides a defect until the forge finds it. That
agreement is not exact for this job, though: `node:26-trixie` (above) is a
floating tag, so the image can pick up 26.8.0 or later without this document
or `ci.yml` changing, and nothing pins the `web` job to 26.7.0 the way the
`wasm` job's own node install does. Exact agreement holds only there — see
that job's section below.

**Several places name a Node version, and nothing keeps them in step:**

| place | what it says | how it can drift |
| ----- | ------------ | ---------------- |
| `.node-version`, repository root | `26` | read by nothing here; drifts unnoticed |
| `web/package.json` | `@types/node` at `^26.2.0` | a types package tracking the runtime major, by convention only |
| `ci.yml`, `web` and `changes` jobs | image tag `node:26-trixie`, once each | a floating tag: picks up 26.8.0 without any file changing |
| `ci.yml`, `test` job | `26.7.0` **twice** — download URL and symlink target | the two halves can disagree with each other |
| `ci.yml`, `wasm` job | `26.7.0` **twice** — download URL and symlink target | the same |
| `mutants.yml`, `sweep` job | `26.7.0` **twice** — download URL and symlink target | the same |
| `pr-title.yml`, `merge-message.yml` and `names-and-paths.yml` | image tag `node:26-trixie`, once each | the same floating tag |
| `Dockerfile`, `web` stage | `FROM node:26-trixie` | the same floating tag |

`.node-version` is read by nothing in this repository, so it is not a
single stated source for the pin, only one more thing that can drift. Bump all of
them together if any one moves, the same discipline `ci.yml` already asks of
`wasm-pack`'s version.

*`ci.yml`'s own comment on the `wasm` job's node step points here for the list.*

**The `wasm` job was on Node 18 and nothing said so.** It installed node with
`apt-get install -y nodejs`, and Debian bookworm's `nodejs` package is
`18.20.4+dfsg-1~deb12u2` — confirmed against Debian's own package index. So the
only thing anywhere that *executes* the compiled module ran on a different major
from every other job. That was not a decision; it is what `apt-get` happened to
ship. It now fetches a checksummed 26.7.0 tarball, the same prebuilt-binary
approach this job already takes for `wasm-pack`. **Guess, not measurement:** the
larger download should be roughly a wash against `apt-get`'s recorded 20–30s,
but no runner was reachable to time it. Confirm against a real run.

## The typecheck, and the compiler that stopped being JavaScript

`"typecheck": "tsc -b"` is unchanged from the TypeScript 6 era and that is the
point: in TypeScript 7, `tsc` **is** the native compiler. Verified rather than
taken on trust — `typescript@7.0.2` declares exactly one bin, `tsc`, which
dispatches through `optionalDependencies` to a platform package that is a
statically linked Go ELF binary. There is no `tsgo` bin in the package; that
name belonged to `@typescript/native-preview`, the preview channel that carried
the port before 7.0 shipped. The package size says the same from the other
side: 24.3 MB unpacked at 6.0.2 against 2.5 MB at 7.0.2.

Measured against this repository's own `tsconfig.app.json` and
`tsconfig.node.json`, cold each time with `node_modules/.tmp` removed between
runs, TS 7 twice rather than once:

| | wall | CPU |
| --- | ---- | --- |
| TS 6.0.3 | 1.511s | 3.19s |
| TS 7.0.2 (run 1) | 0.164s | 0.93s |
| TS 7.0.2 (run 2) | 0.166s | 0.99s |

A full typecheck in under two tenths of a second invites the suspicion that
nothing ran, so that was checked too: injecting `export const probe: number =
"not a number"` into `web/src` made both compilers fail at the identical
position with the identical code, `TS2322`. Project references, `tsc -b`
build mode, `moduleResolution: bundler`, `verbatimModuleSyntax`,
`erasableSyntaxOnly` and `allowImportingTsExtensions` all work on the native
port.

**One behavioural difference, recorded rather than glossed:** on type errors
TS 6 exits `2` and TS 7 exits `1`. Both are non-zero so no gate changes, but
anything that ever tests for a specific code would break.

**One thing this migration found, unasked.** `pnpm -C web outdated` reported
nothing behind, but `pnpm -C web update --latest` bumped four packages anyway —
`vite`, `@vitejs/plugin-react`, `@types/react` and `@types/react-dom`, each one
patch release ahead of what `outdated` had just called current, all still
inside their existing caret ranges. `typescript`, `@types/node` and the
`taiyaku-wasm` `link:` protocol were checked afterward and confirmed
untouched, since `update --latest` does not distinguish a dependency pinned on
purpose from one merely unpinned. A reader who runs `pnpm outdated` alone to
decide whether an update is needed should not trust a clean result on its own.

## Running the compiled module in CI

Until M5b's close, nothing in CI ever executed the compiled `.wasm` module —
`cargo test -p taiyaku-wasm` exercises `binding.rs` as plain Rust, which
catches conversion drift (a transposed `from`/`to`, a dropped half) but not a
codegen break, and `scripts/smoke-wasm.mjs` was a one-line command nobody but
a human ran. The `wasm` job now closes that: after the two `cargo build`
steps above (unchanged, and still the fast fail-fast check that the core and
the binding compile for `wasm32-unknown-unknown` at all), three more steps
fetch and unpack a checksummed `node` tarball, fetch a prebuilt `wasm-pack`
release binary, build the real npm package with `./scripts/build-wasm.sh`,
and run `node scripts/smoke-wasm.mjs` against it — the same two commands a
developer runs locally, unmodified for CI.

**Why a tarball fetch, not a dual-toolchain image.** Reusing the `wasm` job's
existing container (`rust:1-bookworm` when this was measured) and dropping a
`node` binary into it is cheaper than switching to `cimg/rust:1.97-node` or
`catthehacker/ubuntu:rust-latest` (see the image table below): those cost
200 MB–500 MB more and, per that table's own probe, five minutes of cold image
pull. Measured directly on this development machine, not the runner (whose
network this task could not reach): fetching `node-v26.7.0-linux-x64.tar.xz`
(33.5 MB), verifying its checksum against the value pinned in `ci.yml`, and
extracting it took **1.4–1.6 seconds** across three runs. That is not a runner
figure, but it is well under the 200 MB–500 MB / five-minute cost of the
alternative, so the conclusion — stay in this container — does not turn on
closing that gap precisely.

**Why a curl'd binary, not `cargo install wasm-pack`.** Measured directly:
`cargo install wasm-pack --locked` is a multi-minute compile of a tool this
job only *runs*, never links against. A prebuilt release binary is a better
fit — `wasm-pack-v0.15.0-x86_64-unknown-linux-musl.tar.gz` from the project's
GitHub releases is 2.9 MB and was confirmed to resolve and extract to a
working `wasm-pack --version` before being wired into the workflow, rather
than guessed at. It is a static-PIE `musl` binary, so it runs on the
`trixie` (glibc) container without needing a matching libc. `wasm-pack
build`'s default mode also downloads `wasm-bindgen-cli` (pinned to the
version `Cargo.lock` names, `0.2.126`) and `wasm-opt` on first use if neither
is already on `PATH`. The `wasm-bindgen-cli` fetch was tested locally with its
tool cache cleared, forcing a real download rather than a cache hit, and it
still built in under five seconds; the `wasm-opt` fetch was not, since this
machine has a system `wasm-opt` that could not be removed without root to
force it. Upstream (`wasm-pack`'s own source and documentation) confirms the
same download-on-first-use behaviour applies to `wasm-opt`, but that half is
inferred rather than measured.

**What was measured versus inferred.** The node tarball fetch (curl,
checksum, extract), the `wasm-pack` download, and a full
`./scripts/build-wasm.sh` run with that download's binary and a cleared
`wasm-pack` tool cache, were all measured directly on this development
machine — fast on its network (1.4–1.6s for the node tarball, above; well
under a second for the `wasm-pack` binary; a few seconds for the full build
including a fresh `wasm-bindgen-cli` fetch) but not representative of the
Forgejo runner's hardware or network, which this task could not reach to
measure directly (no local `docker` access to replicate `rust:1-bookworm`
here, and pushing a probe branch was out of scope).

**The previous total here is retracted, not adjusted.** This section used to
put the job's addition at roughly 30–60 seconds by taking `apt-get install
nodejs`'s recorded ~20–30s as the dominant term and adding the smaller,
measured pieces to it. `apt-get` was removed from this job, not merely slowed
down or sped up, so there is no dominant-cost figure left to build that
total on — and quietly substituting this development machine's 1.4–1.6s
would smuggle a non-representative number into what read as a runner
estimate. So: the small pieces above are measured, the node fetch's shape (one
~33.5 MB download, checksummed, then extracted) is known, and the `wasm`
job's total wall-clock addition on the actual runner is **unmeasured**.
Confirm against an actual run before writing a new figure here; nothing here
has watched this workflow execute on the real runner.

**The `link:` dependency and a fresh clone.** `web/package.json` depends on
`taiyaku-wasm` via `"link:../crates/taiyaku-wasm/pkg"`, and `pkg/` is
gitignored — it does not exist in a clone that has only ever run `git fetch`.
This is verified rather than assumed, and it was re-verified when the package
manager changed rather than carried over: cloning the repository fresh (so
`crates/taiyaku-wasm/pkg/` is absent entirely) and running
`pnpm -C web install --frozen-lockfile` succeeds anyway, creating a dangling
symlink at `node_modules/taiyaku-wasm` without reading or validating anything
at the far end. `pnpm -C web run build`, `typecheck` and `test` then all pass,
because nothing reachable from any of them *requires* that symlink to resolve.
No `optionalDependencies` fallback was needed.

**Why `link:` and not `file:`, which is what npm used.** Two measurements, both
against pnpm 11.3.0. First, `file:` does not survive the fresh clone at all —
it fails with `ERR_PNPM_LINKED_PKG_DIR_NOT_FOUND` where `npm ci` was content to
dangle. Second, and worse, `file:` *with* the target present resolves to a
hard-linked **copy** in pnpm's store rather than a symlink. Shared inodes make
an in-place edit show through, which makes it look harmless; it is not, because
`scripts/build-wasm.sh` deletes and regenerates `pkg/`, and new files get new
inodes. Simulating exactly that, `web/node_modules/taiyaku-wasm` still served
the **pre-rebuild** file. A developer who rebuilt the binding and reran the gate
would have been testing against the previous build with nothing announcing it.
`link:` is a live symlink and has neither problem. It is pnpm-specific and not
resolvable by other package managers, which costs nothing here: `web` is
`"private": true` and is never published.

**`typecheck` walks into `resolver.ts` without needing it to resolve.**
`tsc -b` type-checks every file `tsconfig.app.json` includes, and `resolver.ts`
is one of them — `reading.ts`'s `import type` from it means `tsc` opens the
file regardless of whether anything imports it as a value, so excluding
`resolver.ts` from the project would not stop it being checked. The
`taiyaku-wasm` import at its top is preceded by a single `@ts-ignore`, not a
`@ts-expect-error`: in a fresh clone the module can't resolve and the ignore
suppresses that one diagnostic, but after `./scripts/build-wasm.sh` has run
locally the import resolves fine and there is no error to suppress — an
`@ts-expect-error` would itself fail in that state, whereas `@ts-ignore` is
silent either way. This was verified in both states, not assumed: with `pkg/`
present, `tsc -b` still catches a real type error introduced elsewhere in
`wasmResolver` (confirming the ignore does not blanket-suppress the file); with
`pkg/` absent, `tsc -b` passes cleanly on the same source. This is the same
fact the `file:` dependency section above rests on, extended one file further:
`resolver.ts` degrades to typechecking against nothing, rather than failing
the job, the day its one import can't be resolved.

## Runner requirements

A registered `forgejo-runner` with:

- a label matching `runs-on: docker`
- Docker support, since every job but `docker` and `site-image` specifies a `container:`
- a Docker socket in the default job container, given by `docker_host` in
  the runner's config, which those two jobs build with
- `container.valid_volumes: ["taiyaku-ci-*"]` in the runner's config, for the
  volumes of the four Rust jobs and `site` (see "Build volumes, and what a run keeps").
  forgejo-runner v12.13.2 drops a volume that list does not allow: it writes
  `[<name>] is not a valid volume, will be ignored` to the job log, creates
  the job's container without that volume and mounts the ones it allows. A
  runner without the setting therefore runs every Rust job with no volume:
  the job builds in `./target` from nothing and passes or fails as it would
  with them. Nothing fails for the setting's absence; the job log and the
  `no volume:` lines of the `Build volumes` step are where it shows.

Two runners take this repository's jobs, both with the `docker` label and
both allowing `taiyaku-ci-*`, so either takes any job. One runs on the storage
server, where `docker_host: automount` mounts the host's Docker socket into a
job's container. The other runs on a desktop machine, in a rootless Docker
whose socket its `docker_host` gives. A job log's first line names the runner
that took the job by its id.

The label was `ubuntu-latest` until it was measured. The forge's runner
advertises `docker`, so every job asked for a label nothing provided and sat in
`waiting` until a later push superseded and cancelled it — sixteen runs, none
of which ever recorded a start. Nothing in the workflow reports this: a job
matching no runner is queued, not failed.

If the runner advertises a different label, change `runs-on:` in `ci.yml` to
match. Check the instance's registered runners under repository settings if
unsure; note that an instance-wide runner shows in neither the repository's nor
the user's `actions/runners` API listing, so an empty list there is not evidence
that no runner exists.

An optional macOS host runner (`labels: ["macos:host"]`) takes `ios.yml`'s
`test` job (`runs-on: macos`). It needs Xcode with an iOS Simulator SDK,
`xcodegen`, node for the coverage floor, and an SVG renderer (`rsvg-convert` from
`librsvg`, for `clients/ios/scripts/render-app-icon.sh`). Because `ios.yml` is outside `ci.yml`
and not in `main`'s required status checks, nothing blocks when that runner is
unavailable.

## Why there are no actions at all

Every job clones with `git` in a `run:` step. No `uses:` anywhere, which is
unusual enough to explain. What follows is about the forge's runner;
`release.yml` runs elsewhere and has a reason of its own ("The public image").

`actions/checkout` is a JavaScript action, and a JS action needs a node inside
the job's container to execute it. `rust:1-trixie` carries no node —
`command -v node` exits non-zero — and this runner does not inject one. A job
combining `container:` with any JS action therefore dies before its first step.

That was measured rather than assumed, because the symptom names none of it:
all three jobs failed inside twenty-five seconds with no output worth reading.
Probe jobs settled it — a container with no action passes, an action with no
container passes, and both together is the only failing combination.

The consequence to keep in mind: **no action can be added to these workflows
while the image is `rust:1-trixie`**. Cache actions, artifact upload and the
rest are all JavaScript actions; the build volumes the Rust jobs mount are not
an action and need none. The escape hatch, when an action is wanted, is an
image carrying both toolchains; two are measured working below.

## Build volumes, and what a run keeps

The four Rust jobs (`lint`, `test`, `default-features`, `wasm`) and `site` keep cargo's
downloads and their built dependencies in named Docker volumes, so that a run
need not download and build the third-party crates again. Nothing has to be
there: with no volume a job builds in `./target` from nothing and gives the
same verdict.

**What is kept, and where.** Seven volumes, named under each job's
`container.volumes` in `ci.yml`:

| Volume | Mounted at | Jobs |
| ------ | ---------- | ---- |
| `taiyaku-ci-cargo-registry` | `/usr/local/cargo/registry` | all five |
| `taiyaku-ci-cargo-git` | `/usr/local/cargo/git` | all five |
| `taiyaku-ci-target-lint` | `/ci/target` | `lint` |
| `taiyaku-ci-target-test` | `/ci/target` | `test` |
| `taiyaku-ci-target-default-features` | `/ci/target` | `default-features` |
| `taiyaku-ci-target-wasm` | `/ci/target` | `wasm` |
| `taiyaku-ci-target-site` | `/ci/target` | `site` |

The first two hold the crates cargo downloads and the git dependencies it
checks out. The other five hold what cargo builds, one volume per job, so the
jobs of one run never wait on each other's build. Every name must match each
runner's `container.valid_volumes` glob, `taiyaku-ci-*`. The mounts are two
directories of cargo's home and not `/usr/local/cargo` itself, because an empty
volume mounted over a directory the image fills is filled from the image once
and hides it from then on: the image's cargo and rustup binaries would stay
the first run's.

**What is not kept.**

- The workspace's own crates. A fresh clone's files are newer than any output
  in the volume, so cargo rebuilds them on every run. It rebuilds them whole:
  the script sets `CARGO_INCREMENTAL=0` for a run that builds in a kept
  directory. The dev profile is incremental, and without that setting each
  workspace crate's incremental state would stay in the directory and the
  next run's Clippy, test build and wasm builds would start from it.
- rustup's download of the pinned toolchain (see "Toolchain note") and the tool
  tarballs each job fetches.
- The `web`, `docker` and `site-image` jobs, `advisories.yml` and `mutants.yml` get no
  volume. What the two image jobs keep between runs is buildx's own layer cache;
  see "The image job".

**The `Build volumes` step.** `scripts/ci-volumes.sh` runs as one step of each
of the five jobs. In `test`, `default-features` and `wasm` it is the step
after the clone, and no earlier, because the script comes from the clone. In
`lint` and `site` it is the step after `Formatting`: `cargo fmt --check` compiles
nothing, so a kept directory has nothing to give it, and a formatting failure
waits for no fetch. The script prints which of its three mount points are
volumes, fetches, takes a build directory, and writes `CARGO_TARGET_DIR` and
`CARGO_INCREMENTAL=0` to `$GITHUB_ENV` for the steps after it. A run that
takes no directory gets neither line, and builds in `./target` as a job with
no volume does.

The step never fails a job, by design. Its `run:` line is the script followed
by `|| echo "not using a build volume: scripts/ci-volumes.sh failed"`, so a
script that fails shows only as that line and a slower job, and a green job
does not show that a volume was used. Read the step's last line: it is either
`build directory:` with the directory in use, or `not using a build volume:`
with the reason. For a script that failed, that reason says only
`scripts/ci-volumes.sh failed`, and the cause is the line above it.

**Inside a target volume.** Cargo builds in a directory named for the toolchain
`rust-toolchain.toml` pins, so moving the pin starts a new directory and
deletes nothing another run may be building in. Each toolchain has two,
`<channel>-a` and `<channel>-b`, because each runner's capacity is 2 and two
runs of one job must not share a directory. Cargo's own build lock does not
keep them apart. It ends with the build, while the tests and the coverage
report go on reading the directory with no lock held, so a second run's
`cargo llvm-cov` would clean and rebuild under the first. And cargo takes an
output newer than its source file as built from it, so a run whose clone is
older than another run's build could pass on the other commit's code.

So the script takes a lock on its directory without waiting and holds it for
the whole job: a background `sleep` inherits the lock's descriptor and lives
until the job's container is removed. A run that finds `-a` locked takes
`-b`. A third run finds both locked and builds in `./target`.

A channel that is not an exact three-part version, such as `stable`, gets no
directory: a floating channel would put two compilers' coverage builds in one
place, which is what `scripts/coverage-build-guard.sh` refuses locally.

Each run marks its directory as used, in a file named `.last-used`. It then
removes every directory of another toolchain in its volume whose mark is more
than two weeks old (`keep_days=14` in the script), taking that directory's
lock first, so a directory a run is building in is kept. A directory with no
mark is given one, since its age is unknown. The pinned toolchain's two
directories are never removed for age. The second is used only when two runs
of one job overlap, so its mark can be old while it is still wanted, and
removing it would leave the next overlapping run to build from nothing.

A directory is renamed to `<name>.removing` before it is removed, still under
its lock. A removal that is cut short, by the job's time limit for one, then
leaves the remainder under a name no run builds in, where a half-removed
directory under its own name would be given a new mark by the next run and
built in by a later one. A run removes any `.removing` directory it finds.

Both lock files are opened for appending, so a lock file that has been
replaced by a link to another file empties nothing.

The `lint` job's check at the declared Rust version runs with the
`CARGO_TARGET_DIR` the step wrote, like every step after it, so it builds in
the directory named for the pin, with an older compiler. It is a `cargo check`
and makes no coverage build.

**The fetch, under a lock.** Cargo's own download lock is a file in its home
directory. Only `registry/` and `git/` of that directory are volumes, so each
job's container has that file to itself, and two jobs could unpack one crate
into the shared registry at once. The script therefore runs one
`cargo fetch --locked` under a `flock` on a file inside the registry volume.
After it every crate `Cargo.lock` names is in the volume, and the cargo calls
that follow have none to download. The first cargo call in a container
installs the pinned toolchain, so the script makes one before it takes the
lock (in `lint`, `Formatting` has made it already), and that install holds up
nobody's fetch. The wait for the lock is
bounded (`flock -w 300`). A fetch that fails, or never gets the lock, prints
`cargo fetch did not finish; the job downloads as it builds`, and the job goes
on.

**Why nothing stale is read.** No step or script reads by name a file an
earlier run left:

- The two files later steps read by name, `target/nextest/default/junit.xml`
  and `target/rust-coverage.json`, are written under the workspace's `target/`
  wherever `CARGO_TARGET_DIR` points, so both are this run's own, in a fresh
  clone. The script makes that directory: `cargo llvm-cov report` does not
  make the parent of its `--output-path`, and with the build elsewhere only
  nextest's junit file would otherwise have made it.
- `cargo llvm-cov`, run without `--no-clean` as CI runs it, removes the
  workspace crates' artifacts and the old profile data from its build
  directory before each run, and keeps the dependencies'. The review of this
  branch checked the profile data on a scratch crate, in one kept directory:
  a function a test ran in one run and no test ran in the next read as not
  executed in the second run's report, and as executed when the second run
  was given `--no-clean`.
- No incremental state is read from a kept directory, because none is written
  to one: see `CARGO_INCREMENTAL=0` under "What is not kept".
- The script sets every cloned file's time to now after it has the directory's
  lock, because the clone was made before the lock was held. It then refreshes
  git's index, which would otherwise report every file as changed.

**Trust.** Any run, a pull request's included, writes the volumes that
`main`'s gate jobs later read, and those jobs execute what the volumes hold:
a kept build script's output is used and a kept proc-macro library is loaded
by rustc, as root in the job's container, without being built again. That is
no wider than what a job has already on a runner that mounts its host's
Docker socket into every job container (see "Runner requirements"). On the
runner with a rootless Docker, whether a job that sets a `container:` gets
that socket too has not been looked at. The forge is sign-in only, and the
image the `docker` job ships never comes from the volumes: that job mounts
none.

**No size cap.** Nothing limits a volume's size, because a wipe under a build
another run is in the middle of fails that run. A toolchain's directory grows
by what a `Cargo.lock` change leaves behind, and in `lint`'s volume also by
what the check at the declared Rust version built before `rust-version`
moved. The registry and git volumes are never pruned: cargo's own cache
collection keeps its record of what was last used in cargo's home directory,
outside the two volumes, so every container starts without one. A step that
took a directory prints the sizes instead: each directory in its target
volume, the registry and the git checkouts. To clear the volumes by hand, do it
on each runner's host, in the Docker that runner uses: wait until that runner
is idle and remove all seven in one command:

    docker volume rm taiyaku-ci-cargo-registry taiyaku-ci-cargo-git taiyaku-ci-target-lint taiyaku-ci-target-test taiyaku-ci-target-default-features taiyaku-ci-target-wasm taiyaku-ci-target-site

**Two runners, a set of volumes each.** The volumes belong to the Docker each
runner uses, and both runners (see "Runner requirements") take the `docker`
label, so either takes any job and the workflow does not choose. Each host
keeps its own seven volumes. A job's first run on a host builds from nothing,
whatever the other host's volume for that job holds, and a run whose jobs are
split between the hosts reads and fills both sets.

**Measured on the forge.** Runs of `ci.yml` on 2026-11-20, named by their
number on the forge's Actions page, with the API's run id in brackets: 1026
(3241), 1027 (3242), 1028 (3245), 1029 (3246), 1031 (3252) and 1032 (3253),
which ran the workflow and script this section describes, and 1030 (3249),
which ran among them: it was pull request #283's, with the same workflow and
script and that pull request's code.
Runs 1026 and 1027 also carried a probe in `wasm`: a volume outside the glob
and a step after `Build volumes`. A time is the job's task in the forge's
tasks API, from `run_started_at` to `updated_at`. A volume is empty in a run
whose `Build volumes` step printed an empty build directory (`0` on the
storage server, `4.0K` on the desktop); it is kept in the first of these
runs, after any empty one, in which the job ran on that runner, and the size
is what that run's step printed for its build directory, which earlier runs
had left.

| Job | Runner | Volume empty | Volume kept | Build directory, kept |
| --- | --- | --- | --- | --- |
| `lint` | storage server | 1026: 5 min 31 s | 1031: 1 min 43 s | 1.8G |
| `test` | storage server | 1026: 8 min 25 s | 1028: 6 min 44 s | 8.6G |
| `default-features` | storage server | none of these runs | 1027: 5 min 43 s | 5.7G |
| `wasm` | storage server | none of these runs | 1027: 27 s | 358M |
| `lint` | desktop | 1027: 2 min 24 s | 1028: 1 min 44 s | 1.8G |
| `test` | desktop | 1027: 2 min 39 s | 1029: 2 min 25 s | 8.6G |
| `default-features` | desktop | 1030: 2 min 38 s | 1032: 1 min 59 s | 5.7G |
| `wasm` | desktop | 1028: 39 s | 1030: 25 s | 360M |

The storage server's `default-features` and `wasm` volumes had been filled
before run 1026, so none of these runs found them empty. In every run on a
kept build directory, each job's `Compiling` lines named the workspace's
crates and no other. The registry and git volumes printed 470M and 1.3M on
the storage server in each of these runs, and 485M and 1.4M on the desktop
from 1027 on; in 1027 the `test` job's fetch filled the desktop's registry.

Each time is a single run on a runner whose load swings: each runner takes two
jobs at a time, from any repository on the forge. Beside 1031's `lint` and
1027's `default-features` on the storage server, and beside 1027's `test`,
1028's `lint` and `wasm`, and 1030's and 1032's `default-features` on the
desktop, a job of another repository's run was in flight for part of the time;
beside each other job in the table, only a job of its own run was. The storage
server gives each job `--cpus 4` and the desktop `--cpus 12`, so a row's two
times can be set against each other, and one runner's times cannot be set
against the other's.

**Two runs at once.** Runs 1031 and 1032 were dispatched three seconds apart,
for a second run of a job to take the `-b` directory. None did. `test` ran on
the desktop both times, and 1032's started two seconds after 1031's had ended;
each other Rust job ran on one runner in one run and on the other in the
other. Every Rust job of both runs took `-a`. A second run taking the other
directory has therefore been seen only on a development machine, in the local
runs below.

**The job bound.** `timeout-minutes: 10` was sized before these figures, from a
worst job of 134 s. It stayed 10 minutes by the owner's ruling (O415), was 20
by the ruling of 2026-12-08 and is 30 by that of 2026-12-26; "Bounding a test's
runtime" gives the reasons.

**What was checked locally.** The script was run case by case in
`rust:1-trixie` on scratch volumes:

- no volume mounted, and a read-only one: the job is left to build in
  `./target`, with nothing written to `GITHUB_ENV`;
- a first run on an empty volume, whose `GITHUB_ENV` file then held
  `CARGO_TARGET_DIR` and `CARGO_INCREMENTAL=0` and whose workspace had a
  `target/`, a second run beside it, which took the other directory, a third,
  which took none, and a run started after the first had gone, which took the
  first directory again;
- channels that are not an exact version: nothing was written;
- the removal: a directory with an old mark went, and one with a recent mark,
  one with no mark, an old one whose lock another container held and the
  pinned toolchain's second directory with an old mark all stayed;
- a removal stopped part way, by a mount point inside the directory that `rm`
  could not remove: what was left was under the `.removing` name, with nothing
  under the directory's own, and the next run removed it;
- lock files that were links to files with content: the run took its
  directory, the old directory beside it was removed, and neither file was
  emptied;
- the clone's file times and git's index after the step;
- two fetches at once into an empty registry: one downloaded, and both could
  then fetch offline;
- the failure paths: a run's own old mark is renewed, an old directory whose
  lock file cannot be opened is kept, another directory that cannot be marked
  does not cost the run its own, a `GITHUB_ENV` file that cannot be written
  leaves the lock released, and the toolchain install does not wait for the
  registry lock.

The directory's lock and the removal's, the removal's age test and its two
guards, the file times, the index refresh, the fetch's lock and the toolchain
install ahead of it, the renewed mark, the place of the `GITHUB_ENV` write,
the `CARGO_INCREMENTAL=0` line and its absence where no directory is taken,
the making of `./target`, each lock file's append mode, the rename ahead of a
removal, the removal of a `.removing` directory and the pinned toolchain's
exemption were then each broken by hand, one at a time, and the case that
covers it watched going red.

The `test` and `wasm` jobs' steps, and `lint`'s up to `Clippy`, were then run
in the same image on scratch volumes. These runs used the script as it stood
before the review's corrections, which wrote no `CARGO_INCREMENTAL=0`:

- the `test` job on volumes an earlier run had filled, against the `test` job
  with no volume: every step of both exited 0, and the two coverage reports
  gave the same line counts for every file. The run on filled volumes compiled
  the workspace's crates and no other, and its `junit.xml` and
  `rust-coverage.json` were under the workspace's `target/`, with neither in
  the volume;
- the fill before it was a run of a different tree, the same commit with an
  uncalled function planted in one `taiyaku-core` file, and its container was
  removed once while the build was compiling. Run again, it exited 0 at every
  step, and its report differed from the other two in the planted file alone.
  The run after it is the one compared above: it reported what the run with no
  volume reported, so no binary the fill built was read. The comparison says
  nothing of the fill's profile data: every run ran the same tests, so the
  fill's counts merged into the report would have read the same. The check on
  a scratch crate, under "Why nothing stale is read", is what covers that;
- the `wasm` job twice on one set of volumes: every step of both exited 0, and
  the second compiled the workspace's crates and no other;
- `lint` up to `Clippy`, with its `Build volumes` step ahead of `Formatting`,
  where it then was: first as committed, which passed, and then on the same
  volumes with an unused variable planted: `Clippy` failed and named the
  planted line, having compiled no crate outside the workspace;
- the script and a `cargo check` with `rust-toolchain.toml`'s channel set to
  the declared Rust version: the script took a new directory, the dependencies
  were compiled in it from nothing, and nothing in the old directory was
  written.

The `default-features` job's steps were run after the corrections, in the
same image: from a tree with a statement planted in one `taiyaku-core`
function, then from the commit itself on the volumes the first run had filled,
then from the commit with no volume. Every step of all three exited 0. The
second run compiled the workspace's crates and no other. After each run on
volumes the build directory's `incremental` directory, which cargo makes
whatever the setting, was empty. All three ran the same number of tests. The
first of them did not start from empty volumes: an earlier attempt, whose
planted function `Clippy` refused as unused, had filled the registry and
left a part-built directory.

The scripts and logs are in `.superpowers/sdd/ci-volumes-evidence/trial/` of
the main checkout, and the review's check on a scratch crate is in `review/`
beside it. Neither directory is committed. All of it ran on a development
machine; none of it is a run on the forge.

**Two approaches not taken.**

- **A cache action after a throwaway node install.** Every cache action is
  JavaScript, `actions/cache` and each Rust-specific wrapper alike, which is
  why `Swatinem/rust-cache` left this workflow with the rest of the actions.
  Installing a node as a job's first step, from the container's own package
  manager, would let one run, since the runner needs a node only when it
  reaches the action. It puts a node install in every Rust job and moves the
  build through the forge's cache store on every run.
- **An image with the dependencies built in.** It needs an image build, a
  registry to hold it and a rebuild on every `Cargo.lock` change.

## Images carrying both Rust and node

Measured on this runner, each by running `actions/checkout` — the step that
fails on `rust:1-bookworm` — followed by `node --version`, `cargo --version` and
a real `cargo fmt --check`:

| Image | Compressed | Result |
| ----- | ---------- | ------ |
| `cimg/rust:1.97-node` | 0.77 GB | works |
| `catthehacker/ubuntu:rust-latest` | 1.05 GB | works |
| `mcr.microsoft.com/devcontainers/rust:1-bookworm` | — | no node |
| `rust:1-bookworm` (control) | 0.57 GB | fails, as predicted |

The control is the point of the table: it failed the same way the real jobs did,
which is what makes the two passes mean something rather than being a guess that
happened to work.

**Not switched, deliberately.** An image change buys JavaScript actions and
nothing else, and caching no longer needs one: the build volumes above keep
the dependencies without an action. The costs are real: `cimg/rust` adds
200 MB and runs as a non-root user, and the probe run
spent five minutes pulling these images before any job started, which is what a
cold layer cache costs on this runner. `catthehacker/ubuntu` is the closer match
to a GitHub-style runner if the deciding factor ever becomes action
compatibility rather than size.

Note that neither image removes the toolchain download described below unless
it ships exactly the version `rust-toolchain.toml` pins.

## Why the clone is authenticated

The instance requires sign-in for all content, so an anonymous fetch is refused
even though this repository is public — the same setting that makes the REST API
reject unauthenticated calls. Without credentials the clone fails with
`could not read Username for 'http://forgejo:3000'`.

The runner supplies `FORGEJO_TOKEN` for this. Note that `FORGEJO_SERVER_URL` is
the runner's own view of the forge, an address on its container network rather
than the public hostname — an unauthenticated clone fails against
`http://forgejo:3000`, not against the public one. The workflow derives the
clone URL from the variable instead of hard-coding either name.

## The image job

`docker` runs on `main` only, and only once `changes`, `lint`, `test`,
`default-features`, `wasm` and `web` have passed: on a push, on a dispatch, and every Sunday at
10:45 UTC (03:45 PDT / 02:45 PST). The weekly run and a dispatch on `main` are
refreshes, there so a week with no merge still ships patched Debian packages; a
dispatch on another branch runs every other job and skips this one. A refresh
builds with `--no-cache-filter runtime`, which reruns the `runtime` stage's
`apt-get upgrade` and `apt-get install`; the job's isolated builder resolves
the base images on every build, so the compiled stages stay cached only while
those are unchanged. It is never a required status: branch protection on `main`
names only `(pull_request)` contexts, and this job never runs on a pull
request.

**It sets no `container:`.** It needs a Docker CLI and a Docker daemon, not a
toolchain. The runner's default image has git and curl. Either runner can take
the job, and it builds with the daemon its runner's `docker_host` names (see
"Runner requirements"). Either way it pushes to the forge's registry, as
`main`'s run 1025 did from the desktop. It installs a static Docker CLI,
29.5.3, and buildx 0.34.0, both by checksum. The daemon reported 29.8.2 on the
storage server in `main`'s run 1021 and 29.10.0 on the desktop in run 1025.

**It builds in an isolated builder named `taiyaku-builder`**, a
`docker-container` driver, so nothing it builds is tagged under the registry
name in the daemon's image store (the throwaway `taiyaku-ci:<sha7>` is loaded
there, and removed). A local `:latest` moving underneath an update watcher would
look to it like no change at all. BuildKit then runs as a container of its own,
outside the `--cpus` the runner gives the job's container (4 on the storage server,
12 on the desktop), so the builder is capped at four CPUs with `cpu-quota=400000`
and `cpu-period=100000`.

**It runs the image before pushing it.** The image is loaded under a throwaway
tag (`taiyaku-ci:<sha7>`) and started. The job waits for its health check to
report `healthy`, and probes `/read/anything` for 200, `/api/me` for 401 and
`/api/nothing-here` for 404 through `taiyaku-probe`. It then removes the
container and the image, and pushes. No other job starts the image, and a
health check that cannot pass would otherwise reach the storage server on a
green pipeline.

**It compiles the commit in, and checks it is there.** Both builds pass
`--build-arg TAIYAKU_COMMIT=` the full commit, which the server stage's
`cargo build` reads through `option_env!` for `/api/about`. The crate's build
script asks git for HEAD, but `.git` is not in the build context, so it finds
no repository and the argument is the only source. The push passes it too
because it rebuilds, and without it would publish a server other than the one
probed. Before the image is removed,
`grep -qaF` over `/usr/local/bin/taiyaku` must find the full commit: a build
that lost the argument still starts and passes every probe. Because the
argument changes with every commit, the server stage's `cargo build` runs on
every push to `main` but one of `site/` alone, a docs-only or web-only one included, rather than being
taken from the layer cache.

**Each probe runs under `timeout 10`**, so a server that accepts a connection
and never answers fails the job quickly instead of holding it until the job's
own timeout.

**`:latest` moves only while `main` holds nothing newer for the app.** Each runner
takes two jobs at once and nothing serialises them, so an older merge's job can
finish after a newer one's, and the order in which pushes finish is not the
order of the merges. Before pushing, the job fetches `main` through the clone's
authenticated remote, under `timeout 60`, and compares it with its own commit,
leaving out `site/` and the two files that may change with it: a commit that
changed only those builds no image of the app, so giving way to it would leave
`:latest` behind. When they differ, or when the
forge cannot be read, it pushes the `sha-<7>` tag alone and says so in the log.
That keeps a stale build from taking `:latest` in nearly every case; a check
followed by a push leaves a small window, in which a newer merge can land between
the two. A refresh tags the same way: it re-pushes the `sha-<7>` of the commit it
built, which is main's tip when the run started, with patched packages, and
`:latest` under the same rule.

**Two secrets**, `REGISTRY_USER` and `REGISTRY_TOKEN`, hold a forge account and
a token with package write access. Without them the job fails at
the `Log in to the forge's registry` step, which runs `docker login` after the
build and the probe have passed; nothing is pushed.

**Its timeout is 60 minutes**, unlike the others' 30. Either runner can take
the job, and nothing has timed a cold image build on the storage server,
which is slower per core than the workstation and carries other
load. A first run also pulls three base images and installs the toolchain
twice. Re-size the figure from the first real runs.

## The site's jobs

[`site/`](../site/README.md) is the home page of taiyaku.app, a small Rust
server. It is a Cargo workspace of its own, with its own lockfile and its own
`rust-toolchain.toml`, so the Rust jobs neither build it nor lint it, and what a
web page needs stays out of the app's dependency tree. The `[workspace]` table
in `site/Cargo.toml` is what makes it one, not `exclude` in the root manifest: in
a worktree under `.worktrees/`, cargo looks past that worktree's root to the main
checkout's manifest, which does not exclude the longer path.

**`site` is a gate job.** It formats, lints and tests, with the toolchain that
`site/rust-toolchain.toml` pins. `tests/app.rs` holds the site's colours,
wordmark, icon and list of licences to the files in `web/` they come from, so a
pull request that changes one of those files runs `site` too.

**The tests also hold a coverage floor: 95% of lines**, two points under the
97.18% measured on 2026-12-30 (310 of 319), rounded down. The uncovered lines are
all in `main.rs`, for a `SITE_ADDR` that is unset, malformed or in use. Proven by
regression the same day: without `tests/stopping.rs` the total is 83.70%, without
`tests/site.rs` 66.46%, and either way the step exits 1. The step prints the table
of files, but not which of them fell.

There is no floor per file, as the app's workspace has. With 95 the site can lose
6 covered lines and still pass, and its smallest file has 9, so none can go dark
unseen. That ends at about 410 lines. The floor also
says little about the words on a page: every page is built when the router is, so
any test that starts it covers them all. What a page has to say needs a test that
reads it.

`check-all.sh` gives the site's coverage build a directory of its own. The site and
the app pin different toolchains, and `scripts/coverage-build-guard.sh` refuses a
directory that another toolchain built in.

**`site-image` publishes from `main`**, on the events the `docker` job runs on
but for a push that `site` need not check, in a builder of its own, `taiyaku-site-builder`. It waits for `changes` and
`site` only, and `docker` does not wait for `site`: a fault in one must not hold
back the other's image. It builds `site/` as its context, starts the image, waits
for its health check, and pushes under the rules and the secrets "The image job"
gives, except that `:latest` compares `site/` alone. A refresh adds `--no-cache-filter runner`, which reruns the `runner`
stage's `apk upgrade`.

## The public image

`.github/workflows/release.yml` publishes `ghcr.io/davey-hughes/taiyaku`, the image
[docs/guide/server.md](guide/server.md) tells people to run. The forge's own image,
above, is another one: it follows `main`, and its registry asks for a sign-in.

**A tag is the release.** It reads `vX.Y.Z`, or `vX.Y.Z-<pre-release>` such as
`v1.0.0-rc1`; any other that starts with `v` fails before the build. Push the one
tag by its name, never with `git push --tags`: GitHub starts nothing when more than
three tags arrive at once.

    git push origin v1.2.3

The forge's push mirror carries the tag to GitHub, where it starts the workflow.
That asks two things of the mirror ([Forgejo's
guide](https://forgejo.org/docs/latest/user/repo-mirror/)):

- It may write to the GitHub repository. This one signs in over SSH with a deploy key
  that has write access. A mirror that signs in with a token needs one that may push
  workflow files too (the Workflows permission, or a classic token's `workflow`
  scope): without it GitHub refuses every push that brings `release.yml`, `main`
  included.
- It has no branch filter, which would leave tags behind.

**The first release needs one step by hand.** GitHub makes a new package private,
even where the repository is public, so nobody can pull the image yet. Once the
workflow has passed, the maintainer opens the package's settings on GitHub and,
under Danger Zone, changes its visibility to public. Later releases stay public,
and GitHub does not let a public package go back to private.

The workflow builds the Dockerfile for linux/amd64, starts the image, probes it with
the same script as the `docker` job, checks that it prints the tag's version, and
pushes that same image rather than a second build of it. It does not run the test
suites, so tag a commit of `main` whose CI is green.

**`scripts/release-tags.sh` picks the image's tags** from the repository's own:

| Release | Image tags |
| --- | --- |
| the newest of all | `:X.Y.Z`, `:X.Y` and `:latest` |
| the newest of its `X.Y`, with a later series out | `:X.Y.Z` and `:X.Y` |
| an older one, built again | `:X.Y.Z` |
| a pre-release | `:X.Y.Z-<pre-release>` |

The order in which builds finish plays no part, so two releases tagged together
cannot leave `:latest` on the older one.

**The tag is the only place a version is written.** The workflow passes it to the
Dockerfile as `TAIYAKU_VERSION`, and `taiyaku --help` prints it on its first line.
Every other build prints the workspace's version, which stays `0.0.0`, so a release
needs no commit of its own. `/api/about` and the label in the sidebar go by the
commit, which the workflow passes as the `docker` job does.

**It uses the job's own token and no secret**, with `contents: read` and
`packages: write` and nothing else. **It uses no actions**: an action's tag can be
moved to other code by whoever owns it, and that code would run beside a token that
can replace the image. GitHub's runner has git, Docker and buildx already. The image
is named after the repository that runs the workflow, so a fork publishes its own.

**Nothing rebuilds it between releases.** The forge's image gets patched Debian
packages every Sunday; the public one keeps those of the day it was built.

`scripts/release-tags.test.mjs` holds the table above and compares the two probe
scripts. The `changes` job and `scripts/check-all.sh` run it, since the workflow
itself runs only once a tag is out.

## The advisory check

`.forgejo/workflows/advisories.yml` checks the workspace's `Cargo.lock` and
`site/Cargo.lock` against
the RustSec database with cargo-deny 0.20.2, a pinned and checksummed release
binary, in the same `rust:1-trixie` container as the Rust gate jobs (lint,
test, default-features, wasm), on the image's own toolchain. The database is
cloned fresh each run, so this is the one check that can go red with nothing
merged, and that is why it is a workflow of its own: an advisory published on a
Saturday must not stop Sunday's rebuild, which exists to ship fixes. For the
same reason it runs weekly, Mondays 15:00 UTC, and on every push to `main`.
Pull requests run it only when they touch either `Cargo.lock`, a manifest,
`deny.toml`, the cargo config or the workflow, so a new advisory does not turn
every open pull request red at once — which is also why it is not a required
status: a pull request that touches none of those never reports it.
`check-all.sh` does not run it: it is not one of the six `ci.yml` jobs the
script mirrors.

`deny.toml` gives the command that checks the same graph locally. How to
accept a finding — an `ignore` entry for one advisory, or the `ADVISORIES_MODE`
repository variable for all of them for a while — is described once, in the
workflow's header.

**This check covers the bundled SQLite.** `rusqlite`'s `bundled` feature
compiles SQLite into the binary, so a SQLite security fix ships by updating
`libsqlite3-sys` in the lockfile, with a `rusqlite` bump when the new release
is outside the range `rusqlite` accepts, and `cargo deny` reports an advisory
against the copy the lockfile holds. The image's weekly refresh does not bring
one: it reruns `apt-get upgrade`, and the image installs no SQLite package for
that to update. jemalloc's C, which `tikv-jemalloc-sys` bundles, is likewise
compiled into the binary, so its fixes too arrive only through the lockfile.

## Why the variables say Forgejo and not GitHub

Forgejo Actions implements GitHub's interface, so its runner exports every value
twice: once under `GITHUB_*`, which is what lets actions written for GitHub work
unchanged, and once under `FORGEJO_*`. Both were measured working on this
instance, and the values are identical — `GITHUB_SERVER_URL` here is
`http://forgejo:3000`, not anything on github.com.

The `FORGEJO_*` set is used because these workflows run on the forge and nowhere
else, and one that read as though it ran on GitHub would invite the question
every time someone opened it. GitHub is not out of the picture: the jobs download
most of their tools from release pages there, `Cargo.toml` and `taiyaku-serve`'s
manifest take two crates from forks there, and the repository has a public mirror
there. `release.yml` runs on that mirror, so it alone uses the `GITHUB_*` names.

## Toolchain note

`rust-toolchain.toml` pins `channel = "1.100.0"` and requests the `wasm32`
target plus `rustfmt` and `clippy`, which makes a fresh local checkout work with
no setup. It names a version rather than `stable` because a rustc release can
change what the coverage gate counts; "Why the Rust floor is 91, and the
toolchain is pinned" has the measurement and how a bump is done.

The tradeoff is in CI. The `rust:1-trixie` tag still floats, and the image
installs its toolchain under its own version number. Whenever that version is
not the pin, rustup fetches the pinned toolchain separately on each job, which
costs a download per job; when it is the pin, rustup adds whichever of
`rustfmt`, `clippy` and the `wasm32` target the image lacks. Either way the gate
jobs compile with the pinned rustc: the floating tag moves the image's system
packages, not the compiler. Pinning the image to the same version would remove
the download, at the cost of bumping both together.

**The `lint` job also checks the workspace at the version it declares.** The step
"Check at the declared Rust version" reads `rust-version` from the root
`Cargo.toml`, installs that release and runs `cargo check --workspace
--all-targets --all-features --locked` with it. A two-part value gets `.0`
appended: cargo reads `1.91` as 1.91.0, while rustup resolves the channel `1.91`
to the newest 1.91.x, a newer compiler than the one declared.

It proves that the locked dependency tree accepts that compiler and that every
target of every workspace crate type-checks with it, dev-dependencies included.
It does not prove more than that:

- **The host target only.** The `wasm32` build is not checked at this version.
- **No test runs at this version**, and `cargo check` links no library, binary
  or test of the workspace, so nothing here shows the workspace links or behaves
  correctly on that compiler.

## Mutation testing

`env -u TAIYAKU_CORPUS cargo mutants --gitignore=true --output <dir>` is the
core of what `scripts/mutants.sh` runs. It runs each mutant's tests under
`cargo test`, not nextest: `.cargo/mutants.toml` sets `test_tool = "cargo"` and
says why, and `scripts/mutants.sh` passes no `--test-tool` to override it.

**`--gitignore=true` is not optional on this repository.** `cargo-mutants`
copies the whole source tree into a scratch directory before mutating it, and
does not honour `.gitignore` by default. `corpus/` is gitignored and is 26 GB
here, with TIFFs at 430 MB a page, and the first run without the flag died
mid-copy:

    Error: Failed to copy .../corpus/.../cwc2-310.tif
    Caused by: No space left on device (os error 28)

Nothing in that message names the corpus or the ignore file, and the natural
misreading is that the machine itself is short of disk — it is not; the copy
filled a 31 GB `/tmp` before a single mutant was tested. `--gitignore=true`
fixes it by making the scratch copy honour the same file `git` already does.

**Every feature is on.** `.cargo/mutants.toml` sets `all_features = true`:
`taiyaku-read`'s RAR backend compiles only with `rar-libarchive`, so a sweep
without it would build none of that file, and every mutant there would be
missed. So the sweep's container installs `libarchive-dev` and `libdav1d-dev`
beside `strace`, and a local sweep needs libarchive's and dav1d's development
files, as the gate does.

**`env -u TAIYAKU_CORPUS`, for the reason "Two profiles, and the gate that
took an hour" above already gives `cargo test`.** `cargo-mutants` rebuilds and
reruns the test binary once per mutant, so leaving the variable set would run
the standing corpus checks and the one-off measurement modules gated on it —
`geometry_experiment` among them — on every mutant a run tries, rather than
once. The baseline in the project notes was taken with the variable stripped.

**`--output target` puts the results in `target/mutants.out`, inside the
working tree, and that is safe.** cargo-mutants never copies a directory named
`mutants.out` into a build directory, nor the top-level `target/` unless
`--copy-target=true` or a `copy_target = true` key in `.cargo/mutants.toml`
asks it to, so the results stay out of every copy.
`--output` does not move the build directories: they go under `TMPDIR`, which
the script sets to `target/mutants-scratch` by default, inside the same
`target/`. A bare `cargo mutants` writes `mutants.out/` at the top of the tree
instead, and `.gitignore` lists it.

**A sweep is not a gate.** `.forgejo/workflows/mutants.yml` runs one when
dispatched by hand, and nothing waits on it. The numbers needed to size a
threshold — how many survivors are genuine gaps against how many are
equivalent mutants that cannot be killed by construction — did not exist
before the baseline in the project notes was measured, and a threshold picked
before its baseline exists is a number chosen to be passed rather than one
that means something. See
the spec `2026-08-10-mutation-testing-and-pedantic-design.md`,
§5, for the fuller argument: it is also why no `--in-diff` PR gate ships
alongside this, since such a gate running the CI-visible suite would report
`solve.rs`'s recurrence as unverified while staying silent about the one
corpus check that actually verifies it.

### Hand-mutation, and the two ways it lies

Writing a test against a survivor needs the mutation applied by hand at least
once, because **a new test passing proves nothing** — the code it tests was
already correct, so a test that asserts nothing passes exactly as loudly as one
that asserts the right thing. The only evidence is watching the test go red
against the mutant. The branch that killed `taiyaku-core`'s survivors got a
false answer from that procedure twice, in opposite directions, and both are
cheap to defend against.

**A mutation that did not land reports PASS.** One edit was written by a Python
helper and was invisible to the `cargo` invocation in the same command: no
`Compiling` line, a 0.02 s build, and a green run. Two processes in one command
had disagreed about the file's contents. Read as evidence, that PASS says "the
test cannot kill this mutant, so it must be equivalent" — and that is precisely
the wrong conclusion that shipped in one agent's first report, on a mutant a
reviewer then killed in twenty-five lines. So: apply the edit with `sed -i`,
**`grep` the file afterwards to confirm it is there**, and check the run
actually rebuilt.

**A mutation left applied poisons everything measured after it.** A reviewer
finished a hand-mutation pass, reported the tree restored and `md5`-verified,
and left `carried >= 0` sitting in `sidecar.rs`. It was caught only because a
later `git cherry-pick` refused to run against a dirty tree — two full-workspace
suite runs before that had been measured against mutated source and had
reported green. So: back the file up with `cp` and restore from the backup
rather than trusting an inverse edit, and **check `git status` before believing
any number**. Do not reach for `git checkout` or `git stash` to undo a
mutation if anything else is running in the same tree.

Both failures share a shape worth naming, because it is the same shape the
whole technique exists to expose: a green result that means "nothing was
tested" is indistinguishable from a green result that means "everything
passed", unless something independent confirms the thing under test was
actually there.

## The pedantic lints, and why they block

The `lint` job's last step, Clippy (pedantic), and its mirror at the end of
`scripts/check-all.sh`'s lint job run

```sh
cargo clippy --workspace --lib --bins --all-features -- -W clippy::pedantic -A clippy::too_many_lines -D warnings
```

and fail on a pedantic site in production code. The `default-features` job's
Clippy (pedantic) step, and its mirror in `check-all.sh`'s block for that job,
run the same command without `--all-features`, because a build with every
feature on compiles out the code a feature turns off, such as `taiyaku-read`'s
`#[cfg(not(rar))]` arms (O872).

**It blocks because an advisory step drifted.** #45 took the workspace to 0
pedantic sites, and under the advisory step it left, which printed its
warnings and failed on none, the workspace had 907 four months later, at #396
(the notes, "O851: pedantic sites before and after library and cli
(2026-12-10)"). A warning that fails nothing is one no one has to read.

**Production code only.** `--lib --bins` checks no test target and no
`#[cfg(test)]` module, so tests keep the default lints, which the blocking
Clippy steps apply to every target. That is also why the group stays out of
`[workspace.lints]`: the table reaches tests too.

**`too_many_lines` is allowed**, because splitting a function for length is a
refactor that finds no defect. The allow is on the command line, after the
group's `-W`, because a `[workspace.lints]` entry cannot switch a pedantic lint
off: cargo passes the table's levels before the `--` arguments, rustc takes the
last matching level, and the trailing `-W clippy::pedantic` turns the lint back
on. Measured with `must_use_candidate = "allow"` in the table: every one of its
sites still fired.

**A new clippy's lints arrive with the pin.** `rust-toolchain.toml` pins the
toolchain (see "Why the Rust floor is 91, and the toolchain is pinned"), so a
lint clippy adds to `pedantic` reaches these steps only through the pull
request that moves the pin. That pull request fixes the lint's sites, or adds
one `-A clippy::<lint>` beside `-A clippy::too_many_lines` in each of its four
runs, two in `ci.yml` and two in `check-all.sh`. `scripts/pedantic-sites.mjs`
sizes the work. It counts one site per file, line, column and lint in the
build that the `cargo clippy` piped into it compiles, so the command in its
usage counts the `lint` job's sites, and the same command without
`--all-features` counts the `default-features` job's.

**How a new site is fixed.** A cast that can truncate, lose its sign or wrap
becomes `T::try_from(x)`, followed by `.expect("…")` only where the code
proves the bound, argued once in a `# Panics` section or in a named helper. A
value read from a file, an archive, a request or the database takes a fallible
path that returns the module's existing error instead, and nothing widens and
then clamps (`(x as u64).min(MAX) as u32`). Two kinds of cast keep `as` under
an `#[expect]`: `cast_precision_loss`, since no fallible integer-to-float
conversion exists, and narrowing a float the code itself widened, as
`stored_f32` in `taiyaku-library`'s `project.rs` does for a `REAL` column the
import writes from an `f32`. Every other site is fixed, or carries a per-site
`#[expect(clippy::<lint>, reason = "…")]` where the fix would read worse.
`similar_names` and `many_single_char_names` judge every binding in a function
together, so their `#[expect]` sits on the `fn`, not on a `let`.

**A stale `#[expect]` fails too.** `unfulfilled_lint_expectations` is a plain
rustc lint, which `-D warnings` denies in both pedantic steps and in both
Clippy steps, where the pedantic group is off. Measured, on this workspace:

| pedantic | the lint would fire | result under `-D warnings` |
| -------- | ------------------- | -------------------------- |
| off      | yes                 | silent, exit 0 |
| on       | yes                 | silent |
| off      | no (stale)          | `error: this lint expectation is unfulfilled`, exit 101 |

So a refactor that removes a cast removes its attribute in the same commit.

## Mutation testing, and why it cannot be a gate

`cargo mutants` changes the source — a `>` becomes a `>=`, a function body
becomes `Ok(())` — and reruns the suite. A mutation the suite still passes
against is a **survivor**: a line the tests execute without asserting anything
about what it does. Coverage cannot see this. A survivor is 100%-covered code
whose behaviour nothing checks.

`.forgejo/workflows/mutants.yml` runs **one crate at a time, dispatched by
hand**, and **gates nothing**. It had a weekly cron until 2026-08-20; the forge's
host is an 8-core machine carrying other containers at a load average around 16,
with no CPU or memory limit on the runner container, and a sweep is hours of
build-and-test. A weekly timer degraded that box for hours, unattended, to
re-measure something that moves at the speed of test-writing.

`docs/mutants-baseline.md` carries a dated log of every sweep, because a manual
job with no record is one nobody can tell has lapsed — read it to decide whether
one is due. Two reasons it cannot be a gate, and the second matters more than the
first:

1. **A full sweep is ~8.5 hours of runner time.** 3,191 mutants took 3 h 12 m
   locally on 2026-08-19, and the forge's runner is **3x slower** — measured
   from `taiyaku-cli`'s own log at ~10 s per mutant against ~3.5 s. Spending
   that unprompted on a job that gates nothing is not a trade worth making, so a
   dispatch takes one crate at a time. `scripts/mutants.sh --since main` is what
   catches a regression as it is written; this is the backstop for code nobody
   touched but whose *tests* somebody weakened, and a backstop that reaches each
   crate monthly is still a backstop.

   The figure was 1,660 mutants in 43 minutes in August, before spec B's scanner
   and spec A2's auth. Quoting it forward is what set the timeout to 1.35x the
   real cost under a comment claiming 6x.
2. **A job that is red by default teaches you to skip it.** 92 survivors are
   recorded and untriaged, and `detect.rs` and `regions.rs` are excluded outright
   rather than swept — writing fixtures against a detector about to be replaced
   is work thrown away. A gate would be red on every commit for a correct reason,
   which is the state in which nobody reads it. `plaintextesports`'s `live-smoke.yml`
   made the same call for the same reason.

**A failure means "go look", not "the build is broken."**

### Two more bounds the timeout does not cover

**A time bound is not a memory bound.** A mutant that removes an allocation
guard does not spin — it allocates. Measured 2026-08-19: two sweeps were killed
by the kernel's OOM killer, one test binary at **36.6 GB** anon-rss and another
at **43.8 GB**, on a 60 GB machine. Neither came near a time bound, because
forty gigabytes takes seconds. Worse, the kernel picks a victim by score rather
than by culprit — the first kill was *invoked by* `kwin_wayland`, which was
simply the next process to ask for memory.

`scripts/mutants.sh` sets `ulimit -v` (16 GB, overridable with
`TAIYAKU_MUTANTS_VM_KB`) before running. It is per-process and inherited, so a
runaway gets an allocation failure, its test aborts, and cargo-mutants records
the mutant as **caught** — which is the right answer, since a mutation that
allocates forty gigabytes has changed observable behaviour and the suite did
notice. Verified both ways: `cargo build --workspace --all-targets` completes
under the cap, and a 4 GB allocation under a 2 GB cap fails cleanly.

A cgroup (`systemd-run --scope -p MemoryMax=`) was tried first and rejected: a
ceiling on the whole run lets one runaway consume the budget and take innocent
concurrent mutants with it, reporting them as caught when nothing tested them.
**False *caught* is the same failure as false green.**

So there are three bounds, for three different runaways: `timeout-minutes` on
the job, cargo-mutants' own per-mutant timeout on a mutant's test run, and
`ulimit -v` on a test's memory. None subsumes another, and the third was
missing until it cost two sweeps and a desktop session.

### The baseline is what makes the output readable

`docs/mutants-baseline.md` records the survivors that have been looked at and
accepted, each with its reason, and `scripts/mutants-baseline.mjs` diffs a run
against it. **A survivor not in the baseline is the whole of what is worth
reading.** Without that, every run prints the same 92 untriaged survivors and
the one new entry is invisible in the middle of them.

**An entry can also be `UNTRIAGED:`, which is a third state and not a weaker
second one.** The first workspace-wide sweep produced 150 survivors; writing 150
verified reasons in one sitting produces 150 sentences that sound like reasons.
So an untriaged entry is silenced in the new-survivor diff — it is not new — and
counted out loud on every run, because nothing about it has been established.
"Accepted" asserts somebody checked; "untriaged" asserts nothing. Collapsing the
two is how a baseline becomes the place defects go to be forgotten. As of
2026-08-20: **13 accepted, 92 untriaged**, the 45 L2 deferrals having left the file when their two source files were excluded from the sweep.

It is also the only memory this project keeps of what has already been checked.
Four whole-branch reviews of spec A2 each returned fifteen findings, and the rate
never fell — because nothing remembered what the previous round had looked at, so
each reviewer re-sampled the whole branch. Coverage records which lines *ran*.
The baseline records which lines have an assertion behind them and which are
known not to, and it is committed, so the answer survives the session that found
it.

An entry is keyed on the mutant's `file:line:col: description`, verbatim. Moving
a function therefore invalidates its entries and its survivors reappear as new.
That is deliberate: matching on the description alone would be stabler and would
carry an accepted survivor across a rewrite that turned it into a real defect,
with the entry still explaining why the old code was fine.

### Sharding, and the ceiling above which no timeout can bind

`taiyaku-cli` is ~3.4 hours on the runner and **cannot fit in one job at any
timeout setting**. Its first attempt was killed at 3 h 01 m with *"The runner
cancelled the job because it exceeds the maximum run time"* — while
`timeout-minutes: 210` sat above that hard limit and had never come near firing.

**A bound above the ceiling cannot bind**, which is the same shape as the two
figures before it: 260 minutes justified as "six times" a measurement that had
doubled, and 210 justified as "three times" a figure from a machine three times
faster. Each was arithmetic on the wrong number.

So the crates are sharded — `cargo mutants --shard i/N`, one job per shard,
sized so no piece exceeds about an hour: cli 5, serve 3, library 3, and one each
for core, read and wasm. `timeout-minutes` is **150**, deliberately *under* the
runner's ceiling rather than over it. If a shard ever reaches it, the answer is
more shards; there is no bigger number available.

Each shard re-runs the unmutated baseline, so N shards cost a little more than
one run divided by N. That is the price of fitting.

`scripts/mutants-baseline.mjs` compares only the mutants a run actually tested,
so a shard reports its own new survivors and says nothing about the rest. That
property came from fixing `--since` and is what makes sharding work without any
further change.

### Running it on a branch

```
scripts/mutants.sh --since main    # only code this branch touched
scripts/mutants.sh --crate taiyaku-serve
scripts/mutants.sh --file 'crates/**/auth.rs'
scripts/mutants.sh                 # everything — the three hours
```

`--since` is the one to reach for before opening a pull request. It passes the
merge-base diff to `cargo mutants --in-diff`, so it mutates what the branch
changed rather than what `main` gained meanwhile.

**A run that reaches no verdict exits non-zero rather than reading as
clean.** `scripts/mutants.sh` goes on only when `cargo mutants` exits 0, 2
(survivors) or 3 (timeouts). It exits 4, saying no mutant was tested, when the
unmutated tree failed to build or pass its tests, and 2 on any other status or
when one of its own commands fails first, keeping 1 for survivors outside the
baseline and, with `--baseline`, for an entry written with the placeholder
reason.

It reads only output this run made. cargo-mutants moves an earlier
`target/mutants.out` aside when it starts, but `--in-diff` stops with status 0
before making one when the diff holds no mutant, which it says on its console
(`Diff changes no Rust source files`, `No mutants to filter` or `Diff file is
empty`). The script runs it with `NO_COLOR=1`, so no colour codes surround
those words, and keeps its console in a file of the run's own,
`target/mutants-console.XXXXXX`, whose name it prints as the run starts; the
marker that shows an earlier directory is named for the run too. With one of
those lines the run is reported as `no mutant in scope`, exit 0, and with none
it exits 2. An earlier run's files are never read as this run's, nor written
into the baseline by `--baseline`.

`mutants-baseline.mjs` then reads `outcomes.json` and exits 2, saying why,
when no mutant's tests ran because every mutant failed to build, or when the
file is absent and the `debug.log` beside it does not say `No mutants found
under the active filters`. Where it does, as for a `--file` matching nothing
or a shard left empty, which `mutants.yml`'s matrix would produce only for a
crate with very few mutants, the run is `no mutant in scope`, exit 0. Its
check that the baseline outcome is `Success` is a second guard, since the
script stops on 4 first. A failed baseline and those exit-2 runs leave an empty
`missed.txt`, the file a clean run leaves, and a run that stops before making
its output directory (a usage error, `--in-diff`'s 5 and 6, or its filter
finding nothing) leaves an earlier run's or none (O414). A run that stopped
partway yet exited 0, 2 or 3 would still be read as a verdict on the mutants
it reached.

### What it cannot tell you

**cargo-mutants does not mutate every expression.** It generated no mutant at
all for `run.b.map(|_| run.a)` in a `match` arm, so O38's defect was invisible to
it both before and after the fix. A file with no survivors is not a verified
file; it is a file with no *known* survivors.

**A non-terminating mutant is reported TIMEOUT, not MISSED.** `left += 1`
becoming `left *= 1` never finishes. cargo-mutants' own per-mutant timeout is
what keeps that a timeout rather than a hung job. `.config/nextest.toml`'s
bound plays no part: `.cargo/mutants.toml` runs a sweep under `cargo test`,
which never reads it, and says why.

**`const { assert!(...) }` makes a mutant unviable rather than caught**, so
clippy's suggested fix for `assertions_on_constants` silently improves the score
without improving anything.
