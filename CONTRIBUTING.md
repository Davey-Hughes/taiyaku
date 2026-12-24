# Contributing

`main` is **linear** — no merge commits — and every commit on it is an
**atomic unit**: it builds and passes the gate on its own. Work happens on a
feature branch and lands as **one squashed commit**, through a **pull
request**. `main` is protected: it does not accept a direct push, so the PR is
the only way in.

    git switch -c my-change
    scripts/check-all.sh --local-only   # what CI cannot run, and the quick checks
    git push -u origin my-change
    gt pr create                    # or open it in the web UI, then once CI is green:
    forge-merge <N>

Run `scripts/check-all.sh --local-only` before pushing. It runs what CI cannot:
the web browser tests, the corpus checks, and a check for Rust sources that
`.gitignore` hides. It adds the quick checks: formatting, the comment guard, the
names-and-paths check, the lockfile, and web's lint and typecheck, with the wasm
package rebuilt for the typecheck to read. Clippy, the test suites and coverage
are left to the PR's five CI jobs, less any that read nothing it changes. They are required checks, so a failure there
holds the merge. Run the tests for what you change while you work on it. See
`docs/ci.md`, "What to run before a push", and, for a run red on the browser
tests alone, "When only the browser tests are red".

The full run mirrors all five CI jobs, for when waiting on CI would be slower:

    scripts/check-all.sh                # all five jobs, and everything above
    scripts/check-all.sh --no-wasm      # same, skipping the wasm job
    scripts/check-all.sh --no-web       # same, skipping the web job
    scripts/check-all.sh --corpus-debug # corpus checks in debug, for overflow checks

The same three options work with `--local-only`. Either mode ends
by listing what it did **not** measure, so a skipped corpus, a missing
`wasm-pack` or an absent `web/node_modules` is stated rather than assumed away,
and only the full run says `all green`. The full run, and `--local-only` with a
corpus, need development files for libarchive and dav1d 1.3.0 or newer
(`libarchive-dev`, `libdav1d-dev`, and `pkg-config` on Debian and Ubuntu;
`libarchive`, `dav1d`, and `pkgconf` on Arch; `dav1d` on Homebrew), because they
build with every feature on, RAR and AVIF custom cover support among them, and
they stop first if either prerequisite is unmet; a plain `cargo build` does
not need them.

The lockfile check is mirrored too: `pnpm -C web install --frozen-lockfile
--lockfile-only` verifies `package.json` and the lockfile agree without
touching `node_modules` — measured at roughly 240ms, cheap enough to run on
every pass (unless `--no-web` skips the job outright). It runs ahead of the
`web/node_modules` check, not inside it, so a fresh clone still gets it — that
is exactly the state where drift is likeliest to have gone unnoticed. Before
the move to pnpm this was the one gap: the equivalent `npm ci` would have
deleted a working `node_modules` on every gate run, so `package.json` and the
lockfile drifting apart passed here and failed the forge, and a developer had
to run the check by hand after changing dependencies. pnpm has a command that
does only the check and nothing else, which is what closed it. See
`docs/ci.md` for the measurement and how it was verified.

The forge enforces the shape that used to be a local script's job: merges are
squash-only, so a PR cannot produce a merge commit or a string of fixup
commits on `main`, and the branch is deleted on merge. "Every commit on `main`
passes CI" survives intact by a different route: a PR cannot merge while its
branch is behind `main`, so the head that CI tested and the tree that lands
are the same tree. Falling behind does not quietly weaken the gate — it blocks
the merge until you rebase.

**The PR description is the commit message.**
`.forgejo/default_merge_message/` overrides the default squash message, which
would otherwise append a `Reviewed-on:` trailer pointing at the PR. The
squashed commit is instead the PR title as its subject and the PR description
as its body, verbatim — so write the description as the commit message you
want on `main`, not as a note to the reviewer.

`SQUASH_TEMPLATE.md` therefore stops at its title line, and the blank line
after it is load-bearing. Forgejo already prepends the description to the
squash prefill on its own, so naming `${PullRequestDescription}` in the
template body wrote it a second time — the shape the merges between `#14` and
`#27` carried until their messages were rewritten. Deleting the trailing blank
line does not undo that either: the template is split on its *first* newline,
and a file with no second part falls back to the default body, which is the
`Reviewed-on:` trailer this template exists to suppress.

Squash commits are wrapped at 72 columns by the forge's `wrap-commit.js`. The
subject is the PR title plus ` (#N)` and is never wrapped or shortened, so:

- **A PR title is at most 65 characters** (64 from PR #1000). The subject must fit in 72 columns,
  and 72 − len(` (#NNN)`) = 65. A longer title cannot be fixed at merge time.
- **A PR description is ordinary Markdown, one line per paragraph, never wrapped by hand.**
  Forgejo renders a single newline in a description as a line break, so a hand-wrapped description
  reads badly on the PR page; the wrapper does the wrapping when the commit is written.

`forge-merge <N>` shows the commit message it will write and asks before
merging; `--dry-run` stops after showing it and `--yes` skips the question.
The web squash merge form has a **Wrap to 72** button that wraps the message
in place and must be pressed before merging.

Three workflows guard the message path:

- `pr-title.yml` runs when a PR is opened, edited, reopened or pushed to, and fails when the title
  plus ` (#N)` is over 72 columns. Its status, `pr-title / check (pull_request)`, is a required
  check on `main` once added to branch protection.
- `merge-message.yml` runs after every push to `main`, rebuilds each commit's message from its PR
  with the wrapper, and fails on a mismatch or a commit without `(#N)`. It cannot block a merge;
  a red mark on `main` is the signal. It skips forced pushes, and fails as a check that could not
  run in a shallow clone, where an ordinary push can look forced.
- `names-and-paths.yml` runs when `pr-title.yml` does and after every push to `main`, and fails
  when the title, the description, a commit or a file holds a name from the name list, a real home
  path or a tailnet host. Its status, `names-and-paths / check (pull_request)`, is a required check
  on `main` once added to branch protection. A PR from a fork always fails it, because it gets no
  secret and the list is one. See `docs/ci.md`, "The names-and-paths check".

Once per clone, so a non-fast-forward `git pull` fails rather than quietly
creating a merge commit:

    git config merge.ff only && git config pull.ff only

That is convenience — `.git/config` is untracked and binds nobody. Branch
protection on the forge is the real constraint.

To work on the web app, start from [Running the web app from a
clone](docs/guide/reading.md#running-the-web-app-from-a-clone) and
[`web/README.md`](web/README.md).

## Licensing your contribution

taiyaku is GPL-3.0-or-later ([LICENSE](LICENSE)), and a contribution comes in
under the same licence. You keep the copyright in what you write.

Opening a pull request also gives the maintainer, Davey Hughes, or a
business Davey Hughes controls, one further permission: a non-exclusive,
worldwide, royalty-free, perpetual and irrevocable licence to copy, modify
and distribute your contribution and works based on it, as part of builds of
taiyaku published through app stores such as Apple's App Store and Google
Play, with or without charge, under the terms those stores require,
including their usage rules and copy protection, and to sublicense them to a
store and its users as far as those terms need.

The reason is that a store's terms restrict what a recipient may do with the
app, and the GPL does not let a licensee add restrictions. Without this
permission a single contribution could keep the iOS app off the store. The
permission applies to a contribution anywhere in the repository, not only in
`clients/ios/`, because code moves between the server, the web app and the
clients.

The maintainer publishes the source of every store build in this repository.

Otherwise the GPL applies as usual:

- Everyone, you included, still gets taiyaku's source under
  GPL-3.0-or-later.
- The permission is not a copyright assignment, and outside store builds it
  gives the maintainer no right to use your contribution under any other
  licence.
- Nobody else gets the permission, beyond what a store and its users need to
  deliver and run the maintainer's builds. A fork is under the GPL alone.

By opening a pull request you confirm that you wrote the contribution or
have the right to submit it on these terms. If any part comes from somewhere
else, say so in the PR, with its licence.
