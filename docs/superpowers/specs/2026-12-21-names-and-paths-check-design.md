# A CI check for private names, home paths and tailnet hosts

Status: design, 2026-12-21. Owner: Davey.

## Why

GitHub mirrors every branch of this repository publicly, and the App Store page will
link to it. On 2026-12-21 the history was rewritten to take out the names of source
sites and scanlation groups, machine details and home paths; a replacement table kept
outside the repository holds those names and the alias each one became. One machine
guards against their return: a pre-push hook that refuses a push carrying a name from
the table. It cannot see a push from another clone (the Mac's, or a contributor's), and
it cannot see a pull request's title and description, which become the squash commit's
message on `main`.

This check closes both gaps in CI: a pull request that brings a private name, a home
path or a tailnet host into `main`, in its files, its commits or its text, cannot merge.

## Goals

- Fail a pull request whose title, description, commit messages, file paths or file
  contents hold a name from the name list, a home path that is not a placeholder, or a
  `*.ts.net` host name.
- Be a required check on `main`, so a hit blocks the merge.
- Tell the author where each hit is and what kind it is, and for a name from the
  replacement table the alias to write instead, without ever printing the name.
- Run the same check in `scripts/check-all.sh`, so a local gate catches a hit before a push.
- Keep the forge's copy of the list in step with the local one, and make a mismatch visible.

## Non-goals

- Stopping a branch from being published. CI runs after the push; by then the forge's
  mirror may have carried the branch to GitHub. The pre-push hook is the only thing that
  prevents that. A red check means: fix the commit that brought the text in, and force-push.
- Finding a site, group or host that is not on the list. Only a person reading the text
  can do that.
- Comments and reviews on the forge, which require sign-in and are not mirrored.
- History before the pull request's merge base; the rewrite searched all of it once.
- Session, simulator, device and book IDs, unless one is added to the list by value.
- Guarding against someone with push access who sets out to read the secret. Anyone who
  can push can change a workflow; the check protects against accidents.

## Anti-goals

- A check that passes when it could not look: a missing or malformed list, a failed API
  call or a clone without the merge base must fail the run, never pass it.
- Output that spreads the names: into CI logs, agent transcripts or the repository.
- Hits on ordinary text, which train people to wave the check through. Every allowed
  pattern needs a reason, and lives in the name list beside the name it covers.

## Constraints

- The names cannot be committed in any form. Hashes are no protection: anyone can hash a
  public list of manga sites and confirm each match. They live in a forge Actions secret.
- A secret reaches workflows run for pushes and for pull requests from branches of this
  repository. A pull request from a fork gets none, and must fail (no list, no check).
- Workflows here clone with git and run no actions (`docs/ci.md`, "Why there are no
  actions at all"), on the `node:26-trixie` image the `web` job uses.
- A required check must report on every pull request, so the workflow has no `paths:`
  filter, and it must run on `edited` to see a changed title or description. That makes
  it a workflow of its own, as `pr-title.yml` is (`docs/ci.md`, "The workflows that are
  not jobs").
- The repository's text must follow the rules it enforces: this document, the tests and
  the docs hold no real name, no home path but a placeholder, and no real address.

## Approaches

- **A. A Node script that ports the history scanner's loose matching.** One script for
  the list's names and the fixed rules, tested with `node --test`, like
  `check-comments.mjs` and `forge-commit-message.mjs`. Costs a port of about 340 lines
  of matching and new tests. **Chosen by Davey.**
- **B. Bring the history scanner (Python) into the repository.** Its matching is proven on
  the whole rewritten history, and the image has Python 3.13. But it walks a whole history
  rather than one pull request, so it needs reshaping anyway; its tests hold a real name
  and would have to be rewritten; and it adds a second language to the CI scripts.
- **C. Exact-case matching, as the pre-push hook does.** Smallest, with no allow list. It
  misses a name written in another case or with spaces, and the people CI is for, those
  working without the table, are the likeliest to write one that way.

## What Davey decided

1. Add the check (2026-12-21).
2. The list is the replacement table's names plus a short local file of extras (other
   services on the NAS, the Apple team ID, device host names and the like), written into
   one forge secret by a local script.
3. Approach A.

## Design

### The name list

One text file, UTF-8, tab-separated, `#` lines are comments. Two kinds of row:

```
name   <find>  <mode>  <category>  <alias>
allow  <find>  <pattern>  <flags>  <reason>
```

- `name` rows come from two sources. The replacement table gives every row whose
  category is `site`, `site-file`, `group` or `machine` and whose scope is `all`, with
  mode `loose` and the row's replacement as the alias. The extras file gives the rest,
  each with mode `loose` or `exact` and no alias.
- `allow` rows come from the scanner's list of ordinary text that looks like a name: a
  hit on a name is allowed where a match of `<pattern>` covers it whole. An allow row
  belongs to the name whose key equals its `<find>`'s key, so it covers every case form
  of that name and no other name. They are private because their patterns spell parts of
  the names.

Size today: the table's 83 qualifying rows give 69 names, since a name's case forms share a
key; the scanner's list gives 7 allow rows; the whole list is about 4.5 KB before the
extras.

The three inputs `build` reads are tab-separated with no quoting, `#` lines are comments,
and the first other line is the header. With invented rows:

```
# the replacement table (only some rows qualify; see above)
find          replace       scope  category  note
Examplesite   Qorvanelte    all    site      a site
examplesite   qorvanelte    all    site      its lower-case form
Somebody Scans  Tilmar Wexs  all   group     a group
someone-pc    host-a        all    machine   a host name
Exampleword   Altword       tests  word      not a name: wrong category and scope

# the scanner's allowed list
find          pattern                       reason
Examplesite   (?i)examplesite[\W_]*theme    a CSS class that predates the site

# the extras file (new with this check)
find          mode   category  note
198.51.100.9  exact  address   the NAS
AB12CD34EF    loose  team-id   the Apple team ID
```

The replacement column is an alias of the same case and length as its find. A table row
qualifies when its category is one of the four and its scope is `all`.

The forge holds the list as the repository secret `NAME_LIST`. Locally it is a file
outside the repository, named by `TAIYAKU_NAME_LIST`. Its digest is the sha256 of
the text with CRLF made LF and trailing newlines reduced to one, so that a paste through
the forge's web page keeps it; the CI run and the local script both print the same line, the digest's
first 12 hex digits with the counts of names and allowed patterns, so a stale forge copy
shows at a glance.

### The fixed rules

These need no secret and are committed in the script:

- **Home paths:** `/home/<user>` and `/Users/<user>` at the start of a path, or under a
  directory that really holds homes (`/var/home`, `/export/home`, `/mnt/<drive>/Users`,
  `/<drive>/Users`, `/Volumes/<disk>/Users`, `/System/Volumes/Data/Users`), or straight after
  a one-letter compiler flag (`-I`, `-L`); `C:\Users\<user>` in any case,
  with any number of backslashes; and a directory name that starts `-home-<user>` or
  `-Users-<user>`, the form an agent's project directory takes. A `home` directory further
  down a path or a URL (`web/src/home/List.tsx`) is ordinary text, and passes. A hit unless `<user>` is one of the placeholders the
  tree uses today: `alice`, `someone`, `x`, `me`, `taiyaku`, `cirunner`. A
  placeholder written in angle brackets (`/home/<user>`) is not a user name and passes.
- **Tailnet hosts:** any `<label>.ts.net` name.

There is no rule for private address ranges. The tree holds about 130 example addresses in
10/8, 172.16/12, 192.168/16 and 100.64/10, many in tests of proxy trust and address
classification that need those ranges. The real addresses (the NAS, other machines,
tailnet addresses) go in the extras as `exact` rows instead.

### Matching

A port of the history scanner's matching, so that CI finds what the rewrite's own search
found:

- A name's **key** is its letters and digits, lowercased. The search is case-insensitive.
- Between two characters of the key, any run of characters that are not Unicode letters
  or digits may stand, of any length: spaces, underscores, hyphens, dots, slashes, quotes,
  zero-width and no-break characters, line breaks and the comment prefixes after them. The
  scanner's pattern is `[\W_]*` on Python `str`, where `\W` is Unicode-aware, so an
  `é` or a CJK character is a letter and breaks a hit. JavaScript's `\W` is ASCII-only,
  so the port needs `[^\p{L}\p{N}]*` with the `u` flag. A text is searched whole, so a
  name may be spread over any number of lines.
- Keys are ASCII letters and digits; `build` refuses a name whose key is not.
- A key of five characters or fewer counts only as a whole word. A word edge is beside
  anything but an ASCII letter or digit, where letters and digits meet, at a small letter
  followed by a capital (`theName`), and at a capital followed by a capital and a small
  letter (`HTMLParser`). A longer key counts inside a word too.
- Escapes are undone before searching, up to five rounds for nested ones: HTML entities;
  string escapes (`\uXXXX` runs, surrogate pairs included, `\u{...}`, `\xHH`, three-digit
  octal, and a backslash before a letter); and URL `%HH` runs. A decoded line break becomes
  a space, so line numbers hold. Both the raw text and the decoded one are searched.
- A file that is not UTF-8 text is searched as bytes: a short key only unbroken, or with a
  NUL between its characters (UTF-16); a longer key as in text.
- Before running a name's pattern, the folded text (lowercase ASCII letters and digits
  only) is tested for the key as a substring; the pattern runs only where that test passes.
  Each text is folded once and every key tested against it, so the cost grows with the
  text, not with the number of names.

The scanner's source (`scan_rewritten.py`, about 340 lines) holds no name and is the
reference for the port; the builder gets a copy outside the repository. Its tests hold a
real name and stay with the owner; the port's tests are written afresh. Where this section
and the source disagree, the source wins, and the plan records the difference.
- An `exact` name matches only as written, case and all, and not beside a letter or digit,
  or a dot with a digit beyond it, so an address does not match inside a longer one but
  does at the end of a sentence.
- The fixed rules are searched in the same raw and decoded texts.

### What is scanned

**A pull request into `main`** (opened, edited, reopened, pushed to):

1. Its title and description, read from the forge's API when the run starts, not from the
   event, so a re-run of an old run checks the text as it is now.
2. Every commit between the merge base and the head: its message, its author's and
   committer's names and emails, the path of each file it adds or changes (a rename counts
   as an add), and the whole of each such file. A clone with no git identity set signs
   commits with an email built from the machine's host name, and host names are on the
   list.
3. The tree at the head: every path and every file.

Each file is read once, by object id, however many commits hold it.

**A push to `main`**: the pushed commits and the tree at the new tip, as a backstop. It
cannot block anything. A forced push is a rewrite, as `merge-message.yml` judges it, and
only its tree is scanned.

**The local gate**: the commits since the base `check-comments.mjs` chooses, and the tracked
files in the working tree. The fixed rules always; the names when `TAIYAKU_NAME_LIST` is
set, and `NOT MEASURED: names from the name list (TAIYAKU_NAME_LIST unset)` otherwise.

**A draft**: `--text <file>` scans one file, such as a pull request description before it is
posted.

### Output and exit status

One line per hit, naming the place and the kind, never the matched text, the line's text or
the name:

```
commit 1a2b3c4d5, docs/notes.md, line 120: a site name from the name list; write its alias, <alias>
PR description, line 3: a name from the name list's extras
README.md, line 4: a home path whose user is not a placeholder
```

For a loose hit, the alias printed is that of the table row whose find is the matched text
exactly, and otherwise that of the name's first row, with a note to match the text's case.

Exit 0 with no hit, 1 with a hit, 2 when the check could not be done: a missing, empty or
malformed list, a list with no name, an API failure, a clone that lacks the merge base, or
any git error. The run never relies on the forge masking the secret in its log.

### The workflow

`.forgejo/workflows/names-and-paths.yml`, workflow `names-and-paths`, job `check`:

- `on: pull_request` with `types: [opened, edited, reopened, synchronize]`, and
  `push: branches: [main]`.
- `concurrency` grouped by pull request number (by sha for a push), cancelling a run in
  progress, as `pr-title.yml` does.
- `node:26-trixie`, the authenticated git clone every workflow here uses, with the full
  history: `ci.yml`'s deepening loop stops at the first merge base, which leaves out older
  commits of a merged side. It fails when the pull request has moved on from the commit the
  run reports on.
- Runs the scripts' own tests first, then the scan, with `NAME_LIST` from the secret
  and `FORGEJO_TOKEN` for the API.
- `timeout-minutes: 10`.

Its status, `names-and-paths / check (pull_request)`, joins `main`'s required checks once
the first run has reported, as `pr-title`'s did.

### Keeping the list in step

`scripts/name-list.mjs`, run locally:

- `build --table <tsv> --allowed <tsv> [--extras <tsv>] --out <file>` writes the list. It
  fails on a row it cannot read, a key that is not ASCII letters and digits, an allowed
  pattern with no reason, and a pattern it cannot carry over. The scanner's patterns are
  Python regular expressions; a leading `(?i)` becomes the `i` flag, syntax JavaScript
  reads differently is rewritten where the meaning carries over exactly, and anything else
  is an error rather than a guess. It drops an allowed row that has no loose name to allow.
- `digest <file>` prints the line the CI run prints.
- `push <file>` sets the forge secret through the API
  (`PUT /repos/{owner}/{repo}/actions/secrets/NAME_LIST`) with a token from the
  environment, then prints the digest. Run it after every change to the table or the extras.

### Tests

`node --test` files beside each script. Every name in a fixture is invented and checked
against the list before commit. Each matching rule has a test that fails when the rule is
removed or reversed: case, separators, a name spread over lines, word edges for short keys,
each escape kind and nesting, bytes and UTF-16, `exact` boundaries, allowed patterns
covering a hit whole and not partly, each fixed rule and each placeholder. So do the exit
status 2 cases and the output's never holding the matched text. Per `AGENTS.md`, each
new test is watched failing against a hand-applied defect.

### Docs

- `docs/ci.md`: the workflow in "The workflows that are not jobs", and a section of its
  own on why the list is a secret, why there is no address-range rule, what the check
  cannot do, and how to update the list.
- `AGENTS.md`: `TAIYAKU_NAME_LIST` under "Build and test", and what a red
  `names-and-paths` check asks for.
- `scripts/check-all.sh`: the step and its `NOT MEASURED` line.

## Calls made in writing this design

Davey has not ruled on these; each is open to his correction.

1. No rule for private address ranges; real addresses go in the extras as `exact` rows.
   The tree's example addresses in tests are the reason.
2. A hit on a table name prints the alias to write, so an author without the table can fix
   it. The alias is public; the log, which requires sign-in, ties it to a place in the
   author's own text.
3. The workflow runs on pull requests (the required check) and on pushes to `main` (a
   backstop), not on pushes to other branches, where a pull request's run follows.
4. The pull request's text is read from the API at run time.
5. Every commit in the pull request is scanned, so a later commit that removes a name does
   not clear the one that added it, as the lanes guide already asks.
6. Commit author and committer identities are scanned.
7. The home-path placeholders are the six the tree uses today.
8. The local gate reads `TAIYAKU_NAME_LIST` and reports `NOT MEASURED` without it.

## Left to the builder

- Whether the scan and the list tool are one script or two, and their module layout.
- How the job hands the secret to the script (an environment variable or a file).
- How the local gate chooses its base, as long as it matches `check-comments.mjs`.
- Whether `scripts/ci-changes.mjs` needs a rule for the new scripts and tests.
- Wording of the output lines, within the rules above.

## Local steps, not for implementers

The real list is built and used only by the session that owns this lane; no subagent sees
the list, the replacement table or the extras.

1. Davey supplies the extras. The session drafts the file from what it knows for him to
   check.
2. Build the list, then scan `main`, every open pull request and every local lane with it.
   Every hit is fixed or given an allowed pattern with a reason before the secret goes up.
   Run `scan_rewritten.py` and the port over the same text (`main`'s tree) and compare
   where they hit; a difference is a port defect until shown otherwise.
3. Scan this branch with the real list before its first push, since its fixtures' invented
   names can only be checked against the list by this session.
4. Push the secret, with Davey's go, and compare the digests.
5. Open the pull request; its own run is the workflow's first. After it merges, add the
   required check to `main`'s protection, with Davey's go.
