# Working on taiyaku

Read [CONTRIBUTING.md](CONTRIBUTING.md) for the gate and the squash merge,
and [docs/status.md](docs/status.md) for where the project stands and what
comes next. This file adds the conventions and traps they leave out.

## Build and test

- Before a push, run `scripts/check-all.sh --local-only`, not the full gate:
  CI's required checks cover the rest (docs/ci.md, "What to run before a push").
  If it is red on browser tests alone, docs/ci.md, "When only the browser tests
  are red", says when the branch may be pushed all the same.
- Quote `scripts/check-all.sh`'s closing line when you report a run:
  `local checks green, CI's jobs not run` with `--local-only`, `all green` for
  the full gate, and either one's `except NOT MEASURED:` list.
- Both modes run web's `browser` test project when Playwright's browsers are
  installed; it needs the wasm package too. CI never runs it, so only a local
  run covers it.
- Web tests live in `web/tests/`, and the file name picks the project
  (`web/vite.config.ts`): `*.test.ts` runs in `node`, `*.test.tsx` in
  `jsdom`, `*.browser.test.tsx` in `browser`. `pnpm -C web test` is the
  `node` project alone; the gate runs `test:coverage` (node and jsdom).
- `TAIYAKU_CORPUS` points the gate at a local directory of real archives for
  the standing corpus checks. Published pages are never committed, but for the
  home page's one of 1926, in the public domain (`site/art/README.md`);
  fixtures are generated or transcribed.
- `TAIYAKU_NAME_LIST` points at a local file holding the name list
  (docs/ci.md, "The names-and-paths check"). Without it the gate checks home
  paths and tailnet hosts only, and reports the names `NOT MEASURED`. A red
  `names-and-paths` check is fixed in the commit or the pull request text it
  names, never by a later commit.
- The match experiment (`crates/taiyaku-cli/src/match_experiment.rs`) reads
  a library only through a view of links to it
  (`match_experiment/alias_view.rs`), never the library itself, and refuses
  a root that is not one. `alias_view::build_alias_view` builds a view from
  `TAIYAKU_ALIAS_MAP` (a map of names, a file), `TAIYAKU_ALIAS_SOURCE` (the
  library) and `TAIYAKU_ALIAS_VIEW` (a path that does not exist yet), each
  an absolute path.
- `.forgejo/workflows/ios.yml` runs the `TaiyakuKit` SwiftPM unit tests (with
  `TAIYAKU_SKIP_LOOPBACK_TESTS=1` skipping those that start a server on
  `127.0.0.1`), holds their coverage to its floors (docs/ci.md, "The iOS
  gate") and makes an XcodeGen iOS Simulator app build, on an optional macOS
  runner; it does not gate merges or `ci.yml`. Simulator tests
  (`clients/ios/README.md`) and the loopback tests (docs/ci.md) stay local.
- Before merging a change to code that only an iOS build compiles, or to its
  tests, run `scripts/ios-simulator-coverage.mjs`, which takes about an hour and
  which no CI job runs ([clients/ios/README.md](clients/ios/README.md#unit-tests-swiftpm);
  its floor is in docs/ci.md, "The iOS gate").
- A pull request runs only the CI jobs that read what it changed
  (`scripts/ci-changes.mjs`; docs/ci.md, "What a pull request runs"). A test
  that starts reading a file outside its own tree needs a rule there.
- In a second worktree, copy `web/node_modules` rather than symlinking it:
  the fonts and licence texts resolve inside it, and Vite will not serve
  them through a link.
- Serve a branch for someone to try with `scripts/try-server.mjs`, and stop it
  by the pid it prints ([web/README.md](web/README.md#trying-a-branch-on-a-server)).
- Put a branch on a device only with `scripts/try-app.mjs`, never `xcodebuild`
  with the regular bundle ID: `--main` is the only way to the regular app.
  `--release` the lane once the branch is merged or dropped
  ([clients/ios/README.md](clients/ios/README.md#trying-a-branch-on-a-device)).
- No CI job builds the touch probe (`clients/ios/TouchProbe`). After a change to
  the `/book` reader's initialiser, or to anything else the probe calls, build
  it by hand: `xcodegen generate`, then the `xcodebuild` command that
  [clients/ios/README.md](clients/ios/README.md#testing-the-book-reader-with-real-touches)
  gives, with `build-for-testing` in place of `test`.
- Before trusting a new test, apply the defect it names by hand and watch it
  fail (docs/ci.md, "Hand-mutation, and the two ways it lies").
- `scripts/mutants.sh --since main` mutation-tests the branch and is not a
  gate. It diffs commits, so commit a fix before re-running it, and run one
  sweep at a time per machine.

## Open items

- Known defects are O-numbered rows in the Open items table of
  `docs/status.md`. Read it before proposing work.
- Closing one is more than the checkbox: rewrite its row to say what was done
  and what remains, add its O-number to the "are now closed ... leaving"
  sentence, and update the counts there and in "What remains: the N open
  items" under "What comes next". Opening one moves those open counts and the
  total that opens the section.
- CI checks only the Rust test count in `status.md`
  (`scripts/status-test-count.mjs`); recount the web figures by running them.

## README and docs

- `README.md` introduces the project to a new user: what it is, a quick
  start, and a Documentation table linking each guide. How-to detail goes in
  a guide. `web/`, `clients/ios/`, `crates/taiyaku-wasm/` and `site/` each have a
  README for building that part.
- `site/` is the home page of taiyaku.app, a Cargo workspace of its own. Its
  `AGENTS.md` holds what applies only there.
- `site/src/privacy.rs` is the iOS app's privacy policy. A change to what the
  app keeps, sends or asks permission for changes the policy in the same PR.
- `docs/guide/`: one guide per user task; a new guide gets a row in the
  README's Documentation table. `docs/sidecar.md`: the sidecar format.
- `docs/status.md`: status and open items. `docs/notes.md`: the working log
  of measurements and decisions, cited by section title. `docs/ci.md`: why CI
  and the gate are built as they are. `docs/mutants-baseline.md`: accepted
  survivors, written by `scripts/mutants.sh --baseline`.
- `docs/contracts/`: shared JSON that the Rust, web and iOS tests load, each
  side the contracts it implements. `docs/superpowers/specs/`: dated
  design records, `YYYY-MM-DD-<topic>.md`. Implementation plans are kept
  outside the repository; a doc cites one as "the plan `<file name>`". If
  your instructions or memory don't say where they are kept, ask the
  maintainer before you look for a plan or write one. Write a plan outside
  the checkout: `docs/superpowers/plans/` is gitignored, so `git status`
  hides a plan there and removing the worktree deletes it.
  `docs/superpowers/notes/`: history moved out of code comments.
- Gitignored and local: `*.jsonl` request logs (the measurement goes in
  `docs/notes.md`), corpora, fixture directories and images. Each committed
  exception gets its own `!` line in `.gitignore` saying why; README images
  are hosted outside the repo.
- A change to behaviour, a command, a flag or the layout updates the README,
  guide or doc that describes it in the same PR. A new doc goes where this
  list puts it; a new kind of doc gets a line here in the same PR, never a new
  file at the repository root.

## Pull requests

- Keep a branch current with `git rebase origin/main`, never a merge of
  main: a range-diff can check a rebase, not a merge's conflict resolutions.
- A title is a plain sentence with no `feat:`-style prefix; a PR that closes
  an open item ends it with `(closes O<n>)`.
- Keep the description short: what it closes or opens, one line per change,
  brief test and review lines.
- Cite no commit that exists only on a PR branch: the squash merge drops it.
- Before merging, check each claim the PR adds to `status.md`, the notes or
  the description (a figure, a cause, a test name) against the code or the
  measurement it cites. A green gate says nothing about prose.
- A green push to `main` publishes the forge's image as `:latest`, unless it
  changed only `site/` (the `docker` job; docs/ci.md, "The image job"), so run the change against a real
  library before merging.
- A `vX.Y.Z` tag publishes the public image, for good: anyone may have pulled it
  (docs/ci.md, "The public image"). Tag only when the maintainer asks.
- A green push to `main` that changed `site/`, or a file its tests read,
  publishes the home page's image, `taiyaku-site`, as `:latest` (docs/ci.md,
  "The site's jobs").

## Conventions

- Say "directory", never "folder", in UI text, docs and new code.
- `scripts/check-comments.mjs` fails history markers in added comments
  (docs/ci.md, "The comment guard"); a comment may point at an O-number, a
  `docs/notes.md` section or a spec.
