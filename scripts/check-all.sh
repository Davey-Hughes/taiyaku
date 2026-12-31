#!/usr/bin/env bash
# The local mirror of CI (.forgejo/workflows/ci.yml), and with `--local-only` the part CI cannot run.
# Run `--local-only` yourself before pushing a branch; nothing runs it for you. The full run is for
# when waiting on CI would be slower: it runs all six jobs whatever the branch changed, where a pull
# request runs only those its changes need.
#
#   scripts/check-all.sh --local-only    # before a push: what CI cannot run, and the quick checks
#   scripts/check-all.sh                 # everything CI runs, plus the corpus checks
#   scripts/check-all.sh --no-wasm       # skip the whole `wasm` job
#   scripts/check-all.sh --no-web        # skip the whole `web` job
#   scripts/check-all.sh --corpus-debug  # corpus checks in debug — see "Two profiles" below
#
# The `web` job additionally runs a small **browser** test project that CI does
# not: it needs downloaded browsers, which CI's `web` job has no cache for and
# would fetch on every run. It covers what no Node environment can — real layout
# and a real image decode — and is named as unmeasured when no Playwright
# browsers are installed.
#
# The point of this file is that the local gate and the CI gate cannot drift: CI's six jobs are
# reproduced here in the same order with the same flags. When a job changes there, change it here.
#
# --- Two profiles, and which one measures what -------------------------------
#
# **Debug: every unit test, and it is the only pass that has overflow checks.** Integer overflow
# panics and `debug_assert!` exist only under `debug_assertions`, and this repository has two of the
# latter that matter — `PageRange::new`'s "page range must not be inverted" and `Run::paired`'s
# equal-length check, both in `taiyaku-core/src/lib.rs`. The `test` job below runs the whole
# workspace in debug and is what exercises them.
#
# **Release: the standing corpus checks.** Those decode and fingerprint real pages, and `image` in
# debug is much slower. They are not a CI job (CI has no corpus), so nothing about the mirror above
# depends on their profile. The first build is slow, since `[profile.release]` here is
# `lto = "thin"` with `codegen-units = 1`.
#
# **The `test` job runs with `TAIYAKU_CORPUS` removed from its environment.** The variable is
# exported at the top of this file, so the job would otherwise inherit it and run the standing
# corpus checks in debug, and the dedicated pass below would then run them again for their output.
# Without the variable the job is also a *truer* mirror of CI, which has no corpus and skips them.
#
# **What the default run does not measure**, named here and again where it happens: the corpus
# checks in release have no overflow checks and neither `debug_assert` above fires, so those two
# invariants are exercised by the unit tests and not over real material. `--corpus-debug` runs that
# pass in debug instead. It is slow — that is the whole reason it is not the default — so it is a
# thing to run when touching `PageRange`, `Run::paired`, or arithmetic on page and slot indices,
# rather than every time.
#
# Anything not measured is named twice — once where it would have run, and again in the closing
# summary, which refuses to print a bare "all green" when something was skipped.
#
# --- what this deliberately does NOT run -------------------------------------
#
# `scripts/mutants.sh`. Mutation testing measures something no gate here can — whether the
# assertions see a defect, rather than whether the lines ran — and it costs far more than this
# file's whole budget. It also has untriaged survivors deferred behind L2, so it is red for a
# correct reason on a clean tree. It runs in `.forgejo/workflows/mutants.yml`, gating nothing, and
# `scripts/mutants.sh --since main` is the version worth running by hand before opening a pull
# request. See docs/ci.md, "Mutation testing, and why it cannot be a gate".
#
# This is the one place the "local gate and CI gate cannot drift" claim above has an exception,
# and it is stated here so that the exception is a decision rather than a gap: `mutants.yml` is
# not one of the six jobs, and nothing waits on it.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

# Parse up front so a typo (`--no-wasmm`) fails immediately rather than silently falling through to
# a full run — a flag that quietly does the opposite of what was asked is the same class of bug as a
# gate that quietly covers less than it claims.
no_wasm=0
no_web=0
corpus_debug=0
local_only=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-wasm)      no_wasm=1 ;;
    --no-web)       no_web=1 ;;
    --corpus-debug) corpus_debug=1 ;;
    --local-only)   local_only=1 ;;
    *)              echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

run() { echo; echo "==> $*"; "$@"; }

# What ran but measured nothing, collected so the last line of output cannot claim more than was
# done. A skip is loud where it happens *and* repeated at the end, because the line where it
# happened has scrolled past a `cargo test` by then.
skipped=()
note_skip() {
  skipped+=("$1")
  echo
  echo "==> NOT MEASURED: $1"
}

# --- the comment guard ---
# The last step of CI's `changes` job, mirrored here. It reads the tree and the branch's diff against
# its merge base with origin/main, so it needs node and git alone, and runs
# whether or not the coverage tools are installed.
comment_guard() {
  if ! command -v node >/dev/null 2>&1; then
    note_skip "the comment guard (node not on PATH)"
  else
    run node scripts/check-comments.mjs --self-test
    run node scripts/check-comments.mjs
  fi
}

# --- the names-and-paths check ---
# The `names-and-paths` workflow, mirrored here over the branch's commits and this checkout's tracked
# files. The names come from a file outside the repository, so without one only the fixed rules run.
# A file that is named and cannot be read fails the gate, since falling back would hide that no name
# was looked for.
names_and_paths() {
  if ! command -v node >/dev/null 2>&1; then
    note_skip "the names-and-paths check (node not on PATH)"
  else
    run node --test scripts/name-match.test.mjs scripts/name-list.test.mjs scripts/check-names-and-paths.test.mjs
    if [ -n "${TAIYAKU_NAME_LIST:-}" ]; then
      run node scripts/check-names-and-paths.mjs
    else
      run node scripts/check-names-and-paths.mjs --fixed-only
      note_skip "names from the name list (TAIYAKU_NAME_LIST unset)"
    fi
  fi
}

# --- the standing corpus checks ---
# Not a CI job: CI has no corpus, so these skip there. `cargo test` captures stderr for passing tests, so a check that skipped and
# one that measured real pages are indistinguishable in the `test` job's output. These run with
# output, or say plainly that they were not run at all. A gate that quietly covers less than it
# claims is the defect this repository exists to avoid in the aligner; it should not ship in the
# gate itself.
corpus_checks() {
  if [ -n "${TAIYAKU_CORPUS:-}" ]; then
    # Already validated and made absolute at the top of this file.
    echo; echo "==> corpus: ${TAIYAKU_CORPUS}"
    if [ "$corpus_debug" -eq 1 ]; then
      echo "==> profile: debug (--corpus-debug) — overflow checks and debug_assert! are live, and this is slow"
      run cargo test --workspace --all-features corpus:: -- --nocapture --test-threads=1
    else
      # The second naming the header promised. A reader who scrolled past the top of this file still
      # sees, right next to the checks themselves, which invariants this pass cannot fail on.
      echo "==> profile: release — no overflow checks, and PageRange/Run's debug_assert!s do not fire"
      echo "    over corpus material; pass --corpus-debug for those. The \`test\` job's unit tests cover them."
      run cargo test --workspace --all-features --release corpus:: -- --nocapture --test-threads=1
    fi
  else
    note_skip "standing corpus checks (TAIYAKU_CORPUS unset)"
  fi
}

# What runs the browser tests on a network of their own, loopback alone: Chromium can fail the
# requests it has waiting when an interface or an address on the machine changes, as with each
# Docker container started or stopped, and a test file that was loading a module then does not run.
# See docs/ci.md, "The browser tests' own network".
own_network=(unshare --user --map-current-user --keep-caps --net
  sh -c 'ip link set lo up && exec "$@"' sh)

# --- the browser tests, which are not a CI job ---
# The forge runs the `node` and `jsdom` projects alone, since its `web` job would download a
# browser on every run. So these are local-only, and named when they cannot run.
#
# They exist for what neither `node` nor `jsdom` can answer: `jsdom` has no
# layout engine and no real `HTMLImageElement.decode()`, and every defect
# this reader has shipped in the page area was visual. See
# `web/tests/PageView.browser.test.tsx`.
browser_tests() {
  # Where Playwright keeps its browsers by default.
  local browsers="${HOME}/.cache/ms-playwright"
  if [ "$(uname -s)" = Darwin ]; then browsers="${HOME}/Library/Caches/ms-playwright"; fi
  if [ ! -d "$browsers" ]; then
    note_skip "the browser tests (no Playwright browsers — run \`pnpm -C web exec playwright install chromium webkit firefox\`)"
  elif "${own_network[@]}" true 2>/dev/null; then
    run "${own_network[@]}" pnpm -C web run test:browser
  else
    run pnpm -C web run test:browser
  fi
}

# The last line of either mode, given what that mode says when nothing was skipped.
closing() {
  echo
  if [ "${#skipped[@]}" -eq 0 ]; then
    echo "$1"
  else
    echo "$1, except NOT MEASURED:"
    for what in "${skipped[@]}"; do
      echo "  - ${what}"
    done
  fi
}

# --- resolve TAIYAKU_CORPUS before anything runs ---
# Absolute, deliberately. `cargo test` runs each package's tests with the
# working directory set to that package's own directory rather than the
# workspace root, so a relative `TAIYAKU_CORPUS=corpus` resolves to
# `crates/taiyaku-serve/corpus` and finds nothing.
if [ -n "${TAIYAKU_CORPUS:-}" ]; then
  if [ ! -d "${TAIYAKU_CORPUS}" ]; then
    echo "error: TAIYAKU_CORPUS=${TAIYAKU_CORPUS} is not a directory" >&2
    exit 1
  fi
  TAIYAKU_CORPUS="$(cd "${TAIYAKU_CORPUS}" && pwd -P)"
  export TAIYAKU_CORPUS
fi

# --- a source file the repository cannot see, which is not a CI job ---
# CI catches this and catches it *late*: a `.rs` file that exists on disk but is
# gitignored compiles perfectly here and fails on the forge with `E0583: file not
# found for module`, three minutes after the push. Nothing else in this gate can
# see it, because every other check reads the working tree rather than the index.
#
# A bare `corpus/` in `.gitignore` matches a directory of that name at any
# depth, so it would swallow `crates/taiyaku-cli/src/corpus/tests.rs` —
# silently, with no complaint from `git add -A`.
#
# `--others --ignored --exclude-standard` lists exactly the files git is hiding,
# and the filter is deliberately narrow: `crates/**/*.rs` only. Generated
# artefacts under `crates/taiyaku-wasm/pkg/` are `.js` and `.ts`, and
# `.taiyaku-cache/` holds no Rust, so neither trips this.
hidden_rust=$(git ls-files --others --ignored --exclude-standard -- 'crates/*.rs' 'site/src/*.rs' 'site/tests/*.rs' || true)
if [ -n "${hidden_rust}" ]; then
  echo "error: Rust sources exist on disk but are gitignored — they will not reach CI:" >&2
  echo "${hidden_rust}" | sed 's/^/  /' >&2
  echo "Check .gitignore for an unanchored pattern matching one of their parent directories." >&2
  exit 1
fi

# In `--local-only` the corpus checks alone link these two, so without a corpus it needs neither.
links_native=1
if [ "$local_only" -eq 1 ] && [ -z "${TAIYAKU_CORPUS:-}" ]; then links_native=0; fi

# --- libarchive's development files, which are not a CI job ---
# The lint and test jobs below build with --all-features, which links libarchive through
# compress-tools' build script, and that script finds it by pkg-config. Without it the gate would
# stop inside clippy with a panic in a crate this repository does not own. CI's jobs install it.
if [ "$links_native" -eq 1 ] && ! pkg-config --exists libarchive 2>/dev/null; then
  cat >&2 <<'EOF'
error: libarchive's development files were not found (pkg-config libarchive).
The gate builds with --all-features, which turns on taiyaku-read's rar-libarchive
feature and links libarchive. Install libarchive-dev and pkg-config (Debian, Ubuntu)
or libarchive and pkgconf (Arch), then run this again. A plain cargo build does not need them.
EOF
  exit 1
fi

# --- dav1d's development files, which are not a CI job ---
# --all-features also turns on taiyaku-serve's avif-dav1d feature, which links libdav1d via pkg-config.
if [ "$links_native" -eq 1 ] && ! pkg-config --exists 'dav1d >= 1.3.0' 2>/dev/null; then
  cat >&2 <<'EOF'
error: dav1d 1.3.0 or newer is required (pkg-config 'dav1d >= 1.3.0').
The gate builds with --all-features, which turns on taiyaku-serve's avif-dav1d
feature and links libdav1d. Install libdav1d-dev and pkg-config (Debian, Ubuntu),
dav1d and pkgconf (Arch), or dav1d (Homebrew), then run this again. A plain cargo build does not need them.
EOF
  exit 1
fi

# --- `--local-only`: what CI cannot run, and the checks that take seconds ---
# The run to make before a push. The jobs it leaves out are required checks on the pull request, so a
# failure there holds the merge. Cheapest first, so a formatting slip is not reported after the
# browser tests. The names-and-paths check is here although CI has it, so that a hit is fixed before
# the push. Its closing line never says "all green", which is the full run's alone.
if [ "$local_only" -eq 1 ]; then
  run cargo fmt --all -- --check
  comment_guard
  names_and_paths
  if [ "$no_web" -eq 1 ]; then
    note_skip "the web checks and the browser tests (--no-web)"
  else
    run pnpm -C web install --frozen-lockfile --lockfile-only
    if [ ! -d web/node_modules ]; then
      note_skip "the web lint, typecheck and browser tests (web/node_modules absent — run \`pnpm -C web install\`)"
    else
      run pnpm -C web run lint
      # Rebuilt every time: the typecheck below reads the package's types, and no pull request job
      # checks web against them, since CI's `web` job has no package.
      if [ "$no_wasm" -eq 1 ]; then
        note_skip "web's types against the current wasm binding (--no-wasm)"
      elif ! command -v wasm-pack >/dev/null 2>&1; then
        note_skip "web's types against the current wasm binding (wasm-pack not on PATH)"
      else
        run ./scripts/build-wasm.sh
      fi
      run pnpm -C web run typecheck
      # Without a package Vite cannot scan these tests' dependencies up front, so it reloads their
      # pages in mid-test.
      if [ ! -f crates/taiyaku-wasm/pkg/package.json ]; then
        note_skip "the browser tests (crates/taiyaku-wasm/pkg absent)"
      else
        browser_tests
      fi
    fi
  fi
  corpus_checks
  closing "local checks green, CI's jobs not run"
  exit 0
fi

# --- a coverage build another rustc made, which is not a CI job ---
# Checked before the lint job, so a stale build is refused in seconds rather
# than after it and a full instrumented build. Local only: CI's coverage build is
# in a fresh clone or a directory named for its toolchain. Under the same tool
# condition as the coverage run below, since without the tools nothing measures.
if command -v cargo-llvm-cov >/dev/null 2>&1 && command -v cargo-nextest >/dev/null 2>&1; then run scripts/coverage-build-guard.sh; fi
# The site's build has a directory of its own, also where CARGO_TARGET_DIR is set: its toolchain is not
# the app's, and the guard would refuse the one build or the other. RUSTC is named because the guard
# asks for it at the repository's top, where the pin is the app's.
if command -v cargo-llvm-cov >/dev/null 2>&1; then
  (cd site && run env CARGO_LLVM_COV_TARGET_DIR="$PWD/target/llvm-cov-target" \
    RUSTC="$(rustc --print sysroot)/bin/rustc" ../scripts/coverage-build-guard.sh)
fi

# --- the `lint` job ---
run cargo fmt --all -- --check
run cargo clippy --workspace --all-targets --all-features -- -D warnings

# **`broken_intra_doc_links` specifically, not `-D warnings`.** A `[`name`]`
# that resolves to nothing is always a defect, and a rename is how it happens.
# Without `--document-private-items` a link in a private item's doc in a library
# is never read, so a rename that breaks it passes. With private items
# documented, a public item's link to its private helper, this workspace's
# convention, resolves, but `private_intra_doc_links` still fires on it, so it
# is allowed. One rule, denied precisely: docs/ci.md, "The doc-link check".
run env RUSTDOCFLAGS="-D rustdoc::broken_intra_doc_links -A rustdoc::private_intra_doc_links" \
  cargo doc --workspace --no-deps --all-features --document-private-items

# --- the check at the declared Rust version ---
# Every other command here compiles with rust-toolchain.toml's pin, and clippy's `incompatible_msrv`
# skips dependencies and `#[test]` or `#[cfg(test)]` code, so either could need more than
# `rust-version` promises unseen.
# The lines that read the value are the ones in ci.yml's step of the same name; docs/ci.md,
# "Toolchain note", says what the check proves and what it does not.
declared=$(sed -n '/^\[workspace\.package\]/,/^\[/s/^rust-version *= *"\([^"]*\)".*/\1/p' Cargo.toml)
case "$declared" in
  "" | *[!0-9.]* | .* | *. | *..* | *.*.*.*) msrv= ;;
  *.*.*) msrv=$declared ;;
  *.*) msrv=$declared.0 ;;
  *) msrv= ;;
esac
if [ -z "$msrv" ]; then
  echo "error: no usable rust-version under [workspace.package] in Cargo.toml (read: '$declared')" >&2
  exit 1
fi

# **A toolchain this machine lacks is named, never fetched**, since CI installs it. Presence is asked
# of `rustup toolchain list` because `cargo +<version>` can install the toolchain it is told to run,
# and the match names this host's triple because a toolchain for another host would not stop that.
# The list is matched in a variable because `grep -q` closing a pipe early reads as a failure under
# `pipefail`, which would report an installed toolchain as absent.
if ! command -v rustup >/dev/null 2>&1; then
  note_skip "the check at the declared Rust version, ${msrv} (rustup not on PATH)"
else
  toolchains="$(rustup toolchain list)"
  host="$(rustup show | sed -n 's/^Default host: //p')"
  case $'\n'"${toolchains}"$'\n' in
    *$'\n'"${msrv}-${host}"$'\n'* | *$'\n'"${msrv}-${host} "*)
      run cargo "+${msrv}" check --workspace --all-targets --all-features --locked
      ;;
    *)
      note_skip "the check at the declared Rust version, ${msrv} (toolchain not installed — \`rustup toolchain install ${msrv} --profile minimal\` measures it)"
      ;;
  esac
fi

# --- clippy's pedantic lints, on production code ---
# `--lib --bins` leaves tests to the default lints of the clippy run above, and
# `too_many_lines` is allowed: splitting a function for length is a refactor
# that finds no defect. A clippy that adds pedantic lints arrives only with the
# pull request that moves rust-toolchain.toml's pin, which fixes their sites or
# adds one `-A clippy::<lint>` to each pedantic run in this file and in ci.yml.
# docs/ci.md, "The pedantic lints, and why they block", says why it blocks.
run cargo clippy --workspace --lib --bins --all-features -- -W clippy::pedantic -A clippy::too_many_lines -D warnings

# --- the `test` job ---
# **`TAIYAKU_CORPUS` is removed from this one's environment**, which is the difference between a
# gate that finishes and one nobody runs — see "Two profiles" at the top. It is also the more
# faithful mirror: CI has no corpus, so this is what CI actually executes. The standing checks are
# not lost: they run in the pass below, which is where their output is read from.
#
# Debug, deliberately and not merely by default: this is the only pass with overflow checks and
# `debug_assert!` compiled in.
#
# `cargo llvm-cov` runs the tests itself, so it replaces the `cargo test` invocation rather than
# joining it — the same trade CI's `test` job makes, and for the same reason: instrumentation on a
# build this gate already pays for, not a second cold compile. A machine without the tool falls
# back to plain `cargo test` and names the skip, rather than failing the whole gate over a coverage
# tool nobody installed.
#
# **The per-file floor is the second command, and it is not a second test run.** `--fail-under-lines`
# is workspace-aggregate and cannot see one module go dark: a module going dark passes as long as it
# accounts for no more covered lines than the slack below.
#
# **The current figure is not written down here, it is printed by the run.** `coverage-floor.mjs`
# derives the slack — `covered - ceil(0.91 * total)` — and the files at or under it from the same
# report it already walks, and prints both on every invocation below. `docs/ci.md` keeps the
# derivation and one dated measurement.
#
# What does not change is the shape: the slack **widens as coverage rises**, so improving coverage
# enlarges the set of modules the aggregate would let go entirely dark. The per-file floor is what
# does not move with the margin, which is the whole reason it exists.
#
# `cargo llvm-cov report` re-renders the profile data the run above already produced — no rebuild, no
# re-run. `--text` and `--json` are mutually exclusive, which is why this is a second command rather
# than another flag on the first.
#
# The `--ignore-filename-regex` appears twice as a result: if the report's is narrower, the excluded
# files leak in at 12–40% and the floor names them; if it is wider, the file count drops, and the
# minimum-file check fires once it falls below the minimum.
#
# Keep the six invocation lines below in step with .forgejo/workflows/ci.yml, which runs them byte
# for byte. The property is checkable: take those six lines from each file, strip the leading
# whitespace and any `run` / `run env -u TAIYAKU_CORPUS` prefix, and the two hash identically. The
# `cargo test` fallback above is the one line with no CI counterpart, deliberately — CI always has
# the tool, because it installs it.
if ! command -v cargo-llvm-cov >/dev/null 2>&1 || ! command -v cargo-nextest >/dev/null 2>&1; then
  command -v cargo-llvm-cov >/dev/null 2>&1 \
    || note_skip "the Rust coverage gate on the test job (cargo-llvm-cov not on PATH — tests still ran, the threshold did not)"
  command -v cargo-nextest >/dev/null 2>&1 \
    || note_skip "the per-test timeout bound, and the Rust coverage gate with it (cargo-nextest not on PATH — the fallback is a plain cargo test, so nothing bounded how long any test could take and neither coverage threshold ran)"
  run env -u TAIYAKU_CORPUS cargo test --workspace --all-features
else
  # A red aggregate threshold must not hide the per-file check that names the file, so the status is
  # held until that check has run. CI does the same with a step condition.
  set +e
  run env -u TAIYAKU_CORPUS cargo llvm-cov nextest --workspace --all-features \
    --ignore-filename-regex '(band_sweep|book_experiment|borrow_frequency|geometry_experiment|match_experiment[/a-z_]*|model_experiment|region_experiment|truth_population|score_corpus|/corpus|test_support)\.rs$' \
    --fail-under-lines 91
  rust_coverage_status=$?
  set -e
  # Guarded the same way the tool above is, and for the same reason: a Rust-only machine without
  # node should not fail the whole gate over the half of it that node runs. CI has no such problem —
  # its `test` job fetches the pinned node tarball — so this branch is local-only.
  if ! command -v node >/dev/null 2>&1; then
    note_skip "the Rust per-file coverage floor (node not on PATH — the aggregate threshold ran, the per-file one did not)"
    [ "${rust_coverage_status}" -eq 0 ] || exit "${rust_coverage_status}"
  else
    # The floor is skipped when `report` fails, so a report left by an earlier run is never read.
    set +e
    run cargo llvm-cov report --json --output-path target/rust-coverage.json \
      --ignore-filename-regex '(band_sweep|book_experiment|borrow_frequency|geometry_experiment|match_experiment[/a-z_]*|model_experiment|region_experiment|truth_population|score_corpus|/corpus|test_support)\.rs$'
    report_status=$?
    if [ "${report_status}" -eq 0 ]; then
      run node scripts/coverage-floor.mjs target/rust-coverage.json
      floor_status=$?
    else
      floor_status="${report_status}"
    fi
    set -e
    [ "${rust_coverage_status}" -eq 0 ] || exit "${rust_coverage_status}"
    [ "${floor_status}" -eq 0 ] || exit "${floor_status}"
  fi
fi

# --- the test count docs/status.md states ---
# `status.md` gives a total test count twice, and nothing else derives either figure, so they are
# checked here.
#
# **This reads the run above rather than running anything.** `.config/nextest.toml` sets
# `junit.path`, so the `cargo llvm-cov nextest` invocation a few lines up writes
# `target/nextest/default/junit.xml` on its way past, and this is a `node` process over an XML file.
# The marginal cost is approximately zero.
#
# Enumerating the tests with `cargo nextest list` instead is a more robust source, but it would
# rebuild the entire workspace, because the coverage step builds with instrumentation and a plain
# `nextest list` cannot reuse those artifacts. `scripts/status-test-count.mjs` records why that
# trade is wrong and how the robustness is recovered without it.
#
# **The guard has to match the condition that WRITES the report, not just the tools this step
# itself needs.** The report is written only on the coverage block's `else` branch, which needs
# *both* `cargo-llvm-cov` and `cargo-nextest`; its fallback runs plain `cargo test` and writes
# nothing. A guard on `cargo-nextest` alone would pass on a machine with nextest but no llvm-cov,
# run this check against a file the fallback never creates, and fail the whole gate with an ENOENT
# about a missing JUnit report — a message pointing at the wrong problem entirely.
#
# So all three are required, and the first two are named in the same order and with the same
# `command -v` form as the block above, so the two conditions can be read against each other.
if ! command -v cargo-llvm-cov >/dev/null 2>&1 \
  || ! command -v cargo-nextest >/dev/null 2>&1 \
  || ! command -v node >/dev/null 2>&1; then
  note_skip "the status.md test-count check (cargo-llvm-cov, cargo-nextest or node not on PATH — the run above took its fallback path, which writes no JUnit report, so the count in the docs was not compared against the tests that ran)"
else
  run node scripts/status-test-count.mjs target/nextest/default/junit.xml docs/status.md
fi

# --- the coverage scripts' tests ---
# A step of CI's `test` job, mirrored here. Node alone, on reports the tests make and stand-ins for
# Apple's programs, so it runs on any machine and starts no simulator.
if ! command -v node >/dev/null 2>&1; then
  note_skip "the coverage scripts' tests (node not on PATH)"
else
  run node --test scripts/coverage-floor.test.mjs scripts/ios-simulator-coverage.test.mjs
fi

# --- the commit-message script's tests ---
# A step of CI's `test` job, mirrored here. Node and git alone, a stand-in forge on localhost, so it
# needs none of the coverage tools and reaches no network.
if ! command -v node >/dev/null 2>&1; then
  note_skip "the commit-message script's tests (node not on PATH)"
else
  run node --test scripts/forge-commit-message.test.mjs
fi

# --- the tests of the try server, its proxy and the try apps ---
# A step of CI's `test` job, mirrored here. Node, git, bash and `ps` alone, stand-ins for the server, for
# tailscale and for Xcode's programs, so it needs none of the coverage tools and reaches no network and no
# device.
if ! command -v node >/dev/null 2>&1; then
  note_skip "the tests of the try server, its proxy and the try apps (node not on PATH)"
else
  run node --test scripts/try-proxy.test.mjs scripts/try-server.test.mjs \
    scripts/try-app.test.mjs scripts/try-app-claims.test.mjs scripts/try-app-icons.test.mjs
fi

# --- the tests of the script that picks a pull request's jobs ---
# A step of CI's `changes` job, mirrored here. This script runs every job itself, whatever changed.
if ! command -v node >/dev/null 2>&1; then
  note_skip "the job-picking script's tests (node not on PATH)"
else
  run node --test scripts/ci-changes.test.mjs
fi

# --- the release workflow's parts ---
# A step of CI's `changes` job, mirrored here. Node and a shell alone, and it reaches no network.
if ! command -v node >/dev/null 2>&1; then
  note_skip "the tests of the release workflow's parts (node not on PATH)"
else
  run node --test scripts/release-tags.test.mjs
fi

comment_guard
names_and_paths

# --- the `default-features` job ---
# Every build above turns every feature on, so this is the only one of what a plain `cargo build`
# makes: no RAR or PDF backend, where taiyaku-read refuses each by name. CI runs it with no libarchive
# installed; here libarchive is installed, so the guard is what proves the default graph does without it.
# hayro's crates need nothing installed, so in CI too the guard is the only check that keeps them out.
# After the status.md test-count check, because `nextest run` rewrites the JUnit report it reads.
echo; echo "==> no RAR, PDF, or dav1d backend in the default build"
tree=$(cargo tree --workspace -e normal,build,dev --prefix none)
case "$tree" in
  *"compress-tools v"*)
    echo "error: the default build depends on compress-tools, which links libarchive; only a RAR feature may bring it in:" >&2
    cargo tree --workspace -e normal,build,dev -i compress-tools >&2
    exit 1
    ;;
esac
# The crate names that start a line, so no workspace crate's path counts.
crates=$(printf '%s\n' "$tree" | sed -n 's/^\(hayro[^ ]*\) v.*/\1/p' | sort -u)
if [ -n "$crates" ]; then
  echo "error: the default build depends on hayro's crates, the PDF backend; only a PDF feature may bring them in:" >&2
  for crate in $crates; do
    cargo tree --workspace -e normal,build,dev -i "$crate" >&2
  done
  exit 1
fi
dav1d_crates=$(printf '%s\n' "$tree" | sed -n 's/^\(dav1d[^ ]*\) v.*/\1/p' | sort -u)
if [ -n "$dav1d_crates" ]; then
  echo "error: the default build depends on dav1d, which links libdav1d; only the avif-dav1d feature may bring it in:" >&2
  for crate in $dav1d_crates; do
    cargo tree --workspace -e normal,build,dev -i "$crate" >&2
  done
  exit 1
fi
run cargo clippy --workspace --all-targets -- -D warnings
run cargo clippy --workspace --lib --bins -- -W clippy::pedantic -A clippy::too_many_lines -D warnings
run env RUSTDOCFLAGS="-D rustdoc::broken_intra_doc_links -A rustdoc::private_intra_doc_links" \
  cargo doc --workspace --no-deps --document-private-items
if ! command -v cargo-nextest >/dev/null 2>&1; then
  note_skip "the per-test timeout bound on the default-features job (cargo-nextest not on PATH — the fallback is a plain cargo test)"
  run env -u TAIYAKU_CORPUS cargo test --workspace
else
  run env -u TAIYAKU_CORPUS cargo nextest run --workspace
fi

corpus_checks

# --- the `wasm` job ---
# taiyaku-core is built for wasm32 in CI, so a change that compiles natively but not for wasm (a
# stray std-only dependency, most often) fails there and not here. Reproduced rather than trusted.
# taiyaku-wasm is built too, and for a second reason: a `wasm_bindgen` signature that cannot cross
# the boundary compiles natively and fails only for this target.
#
# The two `cargo build`s are the fast fail-fast half. The `wasm-pack` build and the smoke run are
# the other half, and they catch a different class: `cargo build` proves the crate compiles for the
# target, while `scripts/smoke-wasm.mjs` *executes* the generated module —
# `cargo test -p taiyaku-wasm` exercises `binding.rs` as plain Rust, which cannot see a codegen
# break. See `docs/ci.md`, "Running the compiled module in CI".
#
# Note that `build-wasm.sh` deletes and regenerates `crates/taiyaku-wasm/pkg`, which is the
# gitignored artefact `web/node_modules/taiyaku-wasm` symlinks to. That is the same thing a
# developer runs by hand; it is called out because this script is otherwise read-only.
if [ "$no_wasm" -eq 1 ]; then
  note_skip "the wasm job (--no-wasm)"
else
  if ! rustup target list --installed | grep -qx wasm32-unknown-unknown; then
    run rustup target add wasm32-unknown-unknown
  fi
  run cargo build -p taiyaku-core --target wasm32-unknown-unknown --all-features
  run cargo build -p taiyaku-wasm --target wasm32-unknown-unknown --all-features

  # CI installs `wasm-pack` from a prebuilt release binary; locally it is whatever is on PATH.
  # Named rather than skipped past, so a machine without it does not read as a full wasm run.
  if ! command -v wasm-pack >/dev/null 2>&1; then
    note_skip "wasm-pack package build and smoke run (wasm-pack not on PATH)"
  elif ! command -v node >/dev/null 2>&1; then
    note_skip "wasm-pack package build and smoke run (node not on PATH)"
  else
    run ./scripts/build-wasm.sh
    run node scripts/smoke-wasm.mjs
  fi
fi

# --- the `web` job ---
# `pnpm -C web run lint` is `biome check ./src ./tests`, which is formatting *and* lint in one
# command — see `docs/ci.md`, "Formatting, and the tool that checks it".
#
# **The lockfile *is* checked here.** CI's install builds `node_modules` from nothing, while
# running the same command locally would delete a working install and rebuild it on every gate
# run, so, left unchecked, a drifted lockfile would pass this script and fail the forge. pnpm has
# a command for exactly the check wanted and nothing else: `--lockfile-only` verifies the lockfile
# satisfies `package.json` without touching `node_modules`. It is run directly rather than piped,
# because a pipe would mask its exit code.
#
# It runs ahead of the `web/node_modules` guard below, deliberately. It needs no install,
# and a fresh clone — no `node_modules` yet — is exactly the state where drift is likeliest
# to go unnoticed.
if [ "$no_web" -eq 1 ]; then
  note_skip "the web job (--no-web)"
else
  run pnpm -C web install --frozen-lockfile --lockfile-only

  if [ ! -d web/node_modules ]; then
    note_skip "the rest of the web job (web/node_modules absent — run \`pnpm -C web install\`)"
  else
    run pnpm -C web run lint
    run pnpm -C web run typecheck

    # `test:coverage` is `--project node --project jsdom --coverage`, so it runs
    # both of the projects CI runs and replaces the separate `test` and
    # `test:jsdom` invocations rather than joining them — the same trade the
    # `test` job makes with `cargo llvm-cov` above, and for the same reason:
    # instrumentation on a run this gate already pays for, not a second pass.
    # The thresholds live in `web/vite.config.ts` and only fire under
    # `--coverage`, so running plain `vitest run` here would have left the web
    # half of the gate enforcing nothing while reading green.
    set +e
    run pnpm -C web run test:coverage
    web_coverage_status=$?
    set -e

    # **The other half of the web coverage gate, and it is not redundant.**
    # `vite.config.ts`'s thresholds are aggregate, and an aggregate cannot see
    # one module go dark. Skipping the whole of `pairing.test.ts` leaves the
    # total almost unchanged, because `App.test.tsx` exercises the same lines
    # through a mounted reader, and every vitest threshold still passes. This
    # check fails on it. vitest cannot express both halves; see the script's own
    # comment for the two forms vitest offers.

    # It runs after a red `test:coverage` too, so the failure names the file; a failing test leaves no
    # report, and the script then exits 2 saying it cannot read one.
    set +e
    run node scripts/coverage-floor.mjs
    web_floor_status=$?
    set -e
    [ "${web_coverage_status}" -eq 0 ] || exit "${web_coverage_status}"
    [ "${web_floor_status}" -eq 0 ] || exit "${web_floor_status}"

    browser_tests
  fi
fi

# --- the `site` job ---
# In a subshell, so that rustup reads the toolchain pin in `site/`.
(
  cd site
  run cargo fmt -- --check
  run cargo clippy --locked --all-targets -- -D warnings
  if ! command -v cargo-llvm-cov >/dev/null 2>&1; then
    run cargo test --locked
  else
    # The directory that the guard near the top has checked.
    run env CARGO_LLVM_COV_TARGET_DIR="$PWD/target/llvm-cov-target" cargo llvm-cov --locked --fail-under-lines 95
  fi
)
# Outside the subshell, which would lose the note.
command -v cargo-llvm-cov >/dev/null 2>&1 \
  || note_skip "the coverage floor on the site job (cargo-llvm-cov not on PATH — its tests still ran, the threshold did not)"

closing "all green"
