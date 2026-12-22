# Names-and-paths check Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A required CI check, mirrored in the local gate, that fails a pull request whose text holds a name from the name list, a home path whose user is not a placeholder, or a tailnet host name.

**Architecture:** Three Node modules in `scripts/`: `name-match.mjs` finds hits in one text, `name-list.mjs` reads, builds, digests and uploads the list, and `check-names-and-paths.mjs` decides what to scan (git, the forge API, files) and reports. The workflow `names-and-paths.yml` runs their tests and the scan with the list from a forge secret; `scripts/check-all.sh` runs the same locally.

**Tech Stack:** Node 26 built-ins only (`node:test`, `node:crypto`, `node:child_process`, `fetch`), git plumbing, the Forgejo API.

**Spec:** `docs/superpowers/specs/2026-12-21-names-and-paths-check-design.md`

## Global Constraints

- No dependencies: Node built-ins only, as every script in `scripts/`.
- No committed file holds a name from the list, a home path whose user is not a placeholder, a real address or a tailnet host, this plan and the tests included. Name fixtures are invented (`Examplesite`, `Zorb`, aliases `Qorvanelte`, `Kelt`). Fixtures for the fixed rules are assembled at run time (`'/home/' + 'bob'`, `'box.tail1234' + '.ts' + '.net'`) so that each file passes the check it tests.
- Implementers never see the name list, the local table, the extras or anything in the lane's state directory except the reference copy their brief names.
- **The reference** is the local scanner, one Python file (copy named in the brief). Where the spec and the reference disagree, the reference wins; report the difference. One known difference, decided here: the reference skips three-line passages it has seen in an earlier text, and the port searches every text whole, so every file's hits are reported. For a text with no repeated passage the two agree.
- Output never holds the matched text, the line's text or a list row. Error messages about the list name a line number only.
- Exit status: 0 no hit, 1 a hit, 2 the check could not be done.
- Home-path placeholders: `alice`, `someone`, `x`, `me`, `taiyaku`, `cirunner`.
- Names: secret `NAME_LIST`; local variable `TAIYAKU_NAME_LIST` (a path); workflow `names-and-paths`, job `check`, status `names-and-paths / check (pull_request)`.
- Digest line, printed by the CI run and by `name-list.mjs digest`: `name list: sha256 <first 12 hex>, <N> names, <M> allowed patterns`, over the text with CRLF made LF and trailing newlines reduced to one.
- Forge address and repository as `scripts/forge-commit-message.mjs` takes them: `FORGE_URL` (default the public forge), `FORGEJO_REPOSITORY` (default `davey/taiyaku`), `FORGEJO_TOKEN`.
- Comments say why (`AGENTS.md`); `scripts/check-comments.mjs` must pass.
- Before trusting a new test, apply the defect it names by hand and watch it fail.

## Review Focus

1. The repository's own files that describe the rules (spec, plan, `docs/ci.md`, the scripts, their tests) must pass the tree scan; a fixture written literally turns `main` red. Pinned in Task 5, Step 6.
2. A pull request description in Markdown: entities, percent-encoded links, code spans, and a `null` body from the API. Pinned in Task 4's `--pr` tests.
3. Binary files: a PNG whose metadata holds a home path, and a UTF-16 file holding a short name. Pinned in Task 2 (bytes) and Task 4 (a binary blob end to end).
4. A branch with a rename, a deletion and a merge commit. Pinned in Task 4.
5. A secret pasted through the web UI with CRLF line endings or without the trailing newline: it must parse and give the local file's digest. Pinned in Task 3.

## Files

- Create `scripts/name-entities.mjs`: generated HTML entity table.
- Create `scripts/name-match.mjs`, `scripts/name-match.test.mjs`: unescaping, name and fixed-rule matching.
- Create `scripts/name-list.mjs`, `scripts/name-list.test.mjs`: the list's format, build, digest, upload.
- Create `scripts/check-names-and-paths.mjs`, `scripts/check-names-and-paths.test.mjs`: the scan command.
- Create `.forgejo/workflows/names-and-paths.yml`.
- Modify `scripts/check-all.sh` (after the comment guard), `scripts/ci-changes.mjs` and its test, `docs/ci.md`, `AGENTS.md`.

Tests run with `node --test <file>` and isolate git as `scripts/ci-changes.test.mjs` does (`GIT_*` stripped, `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_NOSYSTEM=1`). A test that needs the forge stands one up on localhost as `scripts/forge-commit-message.test.mjs` does.

---

### Task 1: Undo escapes

**Files:**
- Create: `scripts/name-entities.mjs`, `scripts/name-match.mjs`
- Test: `scripts/name-match.test.mjs`

**Interfaces:**
- Produces: `export const ENTITIES: Record<string, string>` (`name-entities.mjs`); `export function unescape(text: string): string` (`name-match.mjs`).

- [ ] **Step 1: Generate the entity table.** Python's `html.entities.html5`, keeping each entity whose value holds no character for which `str.isalnum()` is true. An entity that decodes to a letter or digit stays as written: its own letters stop a match just as the decoded letter would, so the result is the reference's. Emit a sorted object literal under a one-line comment naming this command:

```sh
python3 -I -c 'import html.entities, json; e = {k: v for k, v in sorted(html.entities.html5.items()) if not any(c.isalnum() for c in v)}; print("export const ENTITIES = " + json.dumps(e, ensure_ascii=True, indent=1))'
```

- [ ] **Step 2: Write the failing tests** in `scripts/name-match.test.mjs`, one `test` per row, `assert.equal(unescape(input), want)` (JS string literals):

| input | want |
|---|---|
| `'Ex&amp;Zorb'` | `'Ex&Zorb'` |
| `'Ex&amp;ample'` | `'Ex&le'` (as the reference: the second round reads `&amp` again) |
| `'Ex&nbsp;ample'` | `'Ex\u00a0ample'` |
| `'Ex&ampZorb'` | `'Ex&Zorb'` (a legacy name with no semicolon) |
| `'Ex&eacute;x'` | unchanged |
| `'&#69;x&#x61;mple'` | `'Example'` |
| `'&#0;'`, `'&#xD800;'`, `'&#x80;'` | `'\ufffd'`, `'\ufffd'`, `'\u20ac'` |
| `'a\\u0045b'` | `'aEb'` |
| `'\\ud83d\\ude00'` | `'\u{1F600}'` |
| `'\\u{45}'`, `'\\x45'`, `'\\105'` | `'E'` each |
| `'\\u{110000}'`, `'a\\nb'`, `'\\q'` | `' '`, `'a b'`, `'q'` |
| `'Ex%61mple'`, `'%E2%80%8B'`, `'%ff'` | `'Example'`, `'\u200b'`, `'\ufffd'` |
| `'%2561'`, `'&amp;#69;'` | `'a'`, `'E'` (nested, two rounds) |
| six nested `%25` layers over `%61` | five layers undone, one left |
| `'a&#10;b'`, `'a%0Ab'`, `'a\\u000Ab'` | `'a b'` each: a decoded line break becomes a space |

- [ ] **Step 3: Run** `node --test scripts/name-match.test.mjs`. Expected: FAIL, `unescape` is not exported.

- [ ] **Step 4: Implement `unescape`.** Port the reference's `unescape`, `HTML`, `STRING`, `URL` and `NESTED` (order per round: HTML, string, URL; at most five rounds; stop when a round changes nothing; a decoded line break becomes a space). For HTML, port CPython's `html.unescape` replacement (`Lib/html/__init__.py`: numeric references with its invalid-code-point and cp1252 rules, and the longest legacy prefix for a name with no semicolon) over `ENTITIES`; a name not in `ENTITIES` stays as written.

- [ ] **Step 5: Run** the tests. Expected: PASS.

- [ ] **Step 6: Hand-mutate.** Drop the URL decoder, then cap the rounds at 1; each time at least one test fails. Restore.

- [ ] **Step 7: Commit** `git add scripts/name-entities.mjs scripts/name-match.mjs scripts/name-match.test.mjs && git commit -m "Undo HTML, string and URL escapes for the names-and-paths check"`

### Task 2: Match names and the fixed rules

**Files:**
- Modify: `scripts/name-match.mjs`
- Test: `scripts/name-match.test.mjs`

**Interfaces:**
- Consumes: `unescape` (Task 1).
- Produces, from `name-match.mjs`:

```ts
type NameRow = { find: string, mode: 'loose' | 'exact', category: string, alias: string }  // alias '' for extras
type AllowRow = { find: string, pattern: string, flags: string, reason: string }        // pattern in JS 'v' syntax
type NameList = { names: NameRow[], allows: AllowRow[] }
type Hit = { line: number, rule: 'name' | 'home' | 'tailnet', name?: number, matched?: string }
export class MatchError extends Error {}           // message names a row index, never its content
export function keyOf(find: string): string        // lowercase, letters and digits (str.isalnum) only
export function compile(list: NameList): Compiled  // throws MatchError
export function findHits(data: Uint8Array, compiled: Compiled): Hit[]
```

`name` is the index in `list.names` of the first row with that key (loose) or of the row (exact); `matched` is the text the pattern matched, for choosing an alias, never for printing. Hits are distinct by `(line, rule, name)`.

- [ ] **Step 1: Write the failing tests.** List: `Examplesite`/`Qorvanelte` and `examplesite`/`qorvanelte` (loose, `machine`), `Zorb`/`Kelt` (loose, `machine`), `203.0.113.7` (exact, `address`); allow `{find: 'Examplesite', pattern: 'examplesite[[^\\p{L}\\p{N}_]_]*theme', flags: 'i'}`. `findHits(Buffer.from(text), compiled)`:
  - Hit on line 1 for name 0: `EXAMPLE-SITE`, `Example_Site`, `Ex.am.ple site`, `Example\u200bsite`, `Example\u00a0site`, `Example%20site`, `Example&nbsp;site`, `Ex\\u0061mplesite`, `myexamplesites`. `Example\n// site` hits on line 1.
  - No hit: `Example\u00e9site`, `Example\u4e2dsite` (a Unicode letter stops the run).
  - Short key whole words: hit `zorb`, `Zorb2`, `theZorb`, `HTMLZorbParser`; no hit `zorbing`, `ZORBing`, `abzorbcd`.
  - Bytes (not UTF-8: prefix `0xff`): hit `z\0o\0r\0b\0`; no hit `Z O R B`; hit `Example site`.
  - Exact: hit `203.0.113.7`, `at 203.0.113.7.`; no hit `203.0.113.70`, `1203.0.113.7`, `203.0.113.7.5`.
  - Allow: no hit `examplesite-theme`, `Examplesite Theme`; hit `Examplesite page`; hit when the allow pattern covers only part of the match (pattern `site-theme` over `examplesite-theme`).
  - Home (assembled): hit `'/home/' + 'bob'`, `'/Users/' + 'bob'`, `'C:\\Users\\' + 'bob'`, the same with doubled backslashes, `'/-home-' + 'bob-projects'`, `'%2Fhome%2F' + 'bob'`; no hit for each of the six placeholders under `/home/`, `'/Users/me'`, `'/home/<user>'`, `'/-home-<user>-projects'`, `'~/projects'`.
  - Tailnet (assembled): hit `'box.tail1234' + '.ts' + '.net'`; no hit `'*.ts' + '.net'`, `'<label>.ts' + '.net'`, `'box.ts' + '.network'`.
  - Binary: PNG signature bytes followed by `'/home/' + 'bob'` in latin1: a home hit.
  - Lines: a hit on line 3 of four reports 3; one in an escape that decodes a line break reports the raw line.
  - Two names on one line: two hits; one name twice on one line: one hit.
  - `compile` throws `MatchError` for an allow pattern that does not compile, and its message holds no part of the pattern.

- [ ] **Step 2: Run** the tests. Expected: FAIL, `compile` is not exported.

- [ ] **Step 3: Implement `keyOf`, `compile` and `findHits`.**
  - Loose pattern per key, as the reference's `Name`, flags `giv`: `EDGE + key chars joined by GAP + EDGE`, EDGE only for keys of five characters or fewer, where
    `GAP = '[^\\p{L}\\p{N}]*'` and
    `EDGE = '(?:(?<![0-9A-Za-z])|(?![0-9A-Za-z])|(?<=[A-Za-z])(?=[0-9])|(?<=[0-9])(?=[A-Za-z])|(?-i:(?<=[a-z])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])))'`.
    In a text that is not UTF-8 (or holds a NUL), a short key's characters are joined by `\0?` instead.
  - Exact pattern, flags `gv`: the escaped find between `(?<![0-9A-Za-z]|[0-9]\.)` and `(?![0-9A-Za-z]|\.[0-9])`, so a full stop after an address still matches.
  - Views: the text decoded as UTF-8 (replacement characters for bad bytes), plus `unescape` of it when it holds `%`, a backslash or `&`. Prefilter per view: lowercase, keep `[0-9a-z]`; run a name's pattern only if its key is a substring.
  - An allow row belongs to the loose name with its key; a hit is dropped when a match of one of that name's allow patterns (flags `g` + `v` + the row's) spans it whole.
  - Fixed rules on the same views (a text that is not UTF-8 keeps every ASCII byte in its decoding, so it needs no view of its own):
    home paths as the spec's "The fixed rules" gives them (narrowed there after the final review), a hit unless the user is a placeholder (in an agent's directory name, the user ends at the next `-`);
    `TAILNET = /(?<![A-Za-z0-9-])[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.ts\.net(?![A-Za-z0-9-])/gi`.
  - Line of a hit: 1 + the line breaks before its start in the view.

- [ ] **Step 4: Run** the tests. Expected: PASS.

- [ ] **Step 5: Differential check against the reference** (not committed). In a scratch directory under the brief's scratch path, make a git repo whose files are this task's name fixtures, one per file, plus a synthetic table and allowed list in the reference's formats (spec, "The name list"). Run `python3 -I <reference> --repo <repo> --commit HEAD --table <table> --allowed <allowed>` and the port over the same files, and compare the sets of (file, line, name). Expected: equal. Report any difference and which side the spec supports.

- [ ] **Step 6: Hand-mutate.** Remove EDGE; make GAP `[\\W_]*` (ASCII); drop the allow check; drop one placeholder. Each time at least one test fails. Restore.

- [ ] **Step 7: Commit** `git commit -am "Match names from the list, home paths and tailnet hosts"`

### Task 3: The list

**Files:**
- Create: `scripts/name-list.mjs`
- Test: `scripts/name-list.test.mjs`

**Interfaces:**
- Consumes: `keyOf`, `compile`, `MatchError`, the types (Task 2).
- Produces, from `name-list.mjs`:

```ts
export class ListError extends Error {}   // names a file label and line number, never row content
export function parseList(text: string): NameList
export function formatList(list: NameList): string
export function translatePattern(python: string): { pattern: string, flags: string }  // throws ListError
export function buildList(inputs: { table: string, allowed: string[], extras?: string }): NameList
export function digestLine(text: string): string
export async function pushList(text: string, opts: { forge: string, repo: string, token: string }): Promise<void>
```

CLI: `node scripts/name-list.mjs build --table <tsv> --allowed <tsv> [--allowed <tsv>...] [--extras <tsv>] --out <file>`; `digest <file>`; `push <file>`. Exit 2 on any error.

List format (`formatList` writes it, `parseList` reads it): first line `# name list, format 1`; then tab-separated rows `name\t<find>\t<mode>\t<category>\t<alias>` and `allow\t<find>\t<pattern>\t<flags>\t<reason>`; `#` lines and empty lines skipped; a trailing `\r` stripped.

- [ ] **Step 1: Write the failing tests:**
  - `parseList(formatList(list))` deep-equals `list`; also with every `\n` made `\r\n`, and with the final newline removed.
  - `parseList` throws `ListError` naming the line for: an unknown kind, a wrong field count, a mode other than `loose`/`exact`, a loose find whose key is empty or not ASCII, an allow whose key matches no loose name, an empty reason, a pattern `compile` refuses, and a list with no name row. No message contains the row's find.
  - `translatePattern('(?i)examplesite[\\W_]*theme')` gives `{pattern: 'examplesite[[^\\p{L}\\p{N}_]_]*theme', flags: 'i'}`; `'\\bzorb\\b'` gives the Unicode word-boundary form; `'(?<![a-z0-9])zorb'` comes back unchanged with flags `''`; it throws for `'(?s)x'`, `'a(?i)b'`, `'\\Ax'`, `'[\\b]'`.
  - `buildList` from a table (header `find replace scope category note`) holding one row of each of the four categories with scope `all`, a `tests` row and a `word` row; an allowed file (header `find pattern reason`) with one row for a table name and one for no name; extras (header `find mode category note`) with an exact and a loose row: names are the four table rows (mode loose, alias the replace column) then the two extras (alias `''`); allows hold the one row that names a table name, translated. Headers that differ, a row with the wrong field count, and an empty reason throw `ListError` naming file and line.
  - `digestLine` gives the same line for a text, its CRLF form and its form without the final newline, and matches `/^name list: sha256 [0-9a-f]{12}, \d+ names, \d+ allowed patterns$/`.
  - `pushList` against a localhost server: one `PUT /api/v1/repos/<repo>/actions/secrets/NAME_LIST` with `Authorization: token <token>` and JSON body `{data: text}`; a 500 throws an error that does not contain the text.
  - CLI: `build` then `digest` prints the digest line; a bad table exits 2 with no row content on stderr.

- [ ] **Step 2: Run** `node --test scripts/name-list.test.mjs`. Expected: FAIL.

- [ ] **Step 3: Implement.** `translatePattern`: a leading `(?i)` becomes flag `i`; outside or inside a class, `\\w` becomes `[\\p{L}\\p{N}_]`, `\\W` becomes `[^\\p{L}\\p{N}_]`, `\\d` becomes `\\p{Nd}`, `\\D` becomes `\\P{Nd}`; outside a class `\\b` and `\\B` become the Unicode word-boundary lookarounds over `[\\p{L}\\p{N}_]`; any other inline flag group, any other backslash-letter escape but `\\s \\S \\n \\t`, and `\\b` inside a class are errors; the result must compile with flag `v` plus its own. `buildList` takes table rows whose category is one of the four in `scripts/name-list.mjs` and scope `all`, in table order, and drops allowed rows whose key matches no name, as the reference does. `pushList` uses `fetch`.

- [ ] **Step 4: Run** the tests. Expected: PASS.

- [ ] **Step 5: Hand-mutate.** Skip the CRLF strip; let an allow row with no name through; keep `tests`-scope rows. Each time at least one test fails. Restore.

- [ ] **Step 6: Commit** `git add scripts/name-list.mjs scripts/name-list.test.mjs && git commit -m "Build, digest and upload the names-and-paths check's list"`

### Task 4: The scan command

**Files:**
- Create: `scripts/check-names-and-paths.mjs`
- Test: `scripts/check-names-and-paths.test.mjs`

**Interfaces:**
- Consumes: `parseList`, `digestLine`, `ListError` (Task 3); `compile`, `findHits` (Task 2).
- Produces the CLI the workflow and the gate run:

```
node scripts/check-names-and-paths.mjs [--base <rev>] [--fixed-only]   # local: commits since the merge base, tracked files in the working tree
node scripts/check-names-and-paths.mjs --pr <N> --base <rev>           # CI: the PR's title and body from the API, its commits, the tree at HEAD
node scripts/check-names-and-paths.mjs --push <before> <after>         # CI: the pushed commits and the tree at <after>
node scripts/check-names-and-paths.mjs --text <file> [--fixed-only]    # one file, such as a draft PR description
```

The list comes from `NAME_LIST` (its text) or else the file `TAIYAKU_NAME_LIST` points at. With neither, exit 2 unless `--fixed-only`, which runs the fixed rules alone and is refused (exit 2) with `--pr` or `--push`. The local base defaults to the merge base of HEAD and `origin/main`, chosen and refused as `scripts/check-comments.mjs`'s `resolveBase` does.

What is read: commits `merge-base..HEAD` oldest first (message from the raw object; author and committer as `name <email>`; files from `git diff-tree --stdin --root -m -r -z --raw --no-abbrev --no-renames`, deletions skipped, and of a submodule only its path searched); then the tree (`git ls-tree -r -z` at HEAD or `<after>`; locally `git ls-files -z` read from disk, a missing file skipped). Each blob is read once by object id through `git cat-file --batch` and its hits reported at the first place it is met. Each path is searched as text; a path with a hit is called `the file with object <sha>` everywhere. `--push`: when `<before>` is all zeros, missing, or not an ancestor of `<after>`, only the tree is read, and a line says so; a shallow clone is exit 2.

Output, one line per hit, to stdout, `<where>: <what>`:

- where: `PR title` · `PR description, line N` · `commit <sha9>, message, line N` · `commit <sha9>, author` · `commit <sha9>, committer` · `commit <sha9>, the path of <file>` · `commit <sha9>, <file>, line N` · `<file>, line N`
- what: `a <category> name from the name list; write its alias, <alias>`, plus ` (match the case of the text)` unless the matched text equals a row's find, whose alias is then the one given · `a name from the name list's extras (<category>)` · `a home path whose user is not a placeholder` · `a tailnet host name`

Last line: `names and paths: <digest line, or "fixed rules only">; <C> commits, <F> files, <P> paths: <K> hits`.

- [ ] **Step 1: Write the failing tests** (scratch repos; list as in Task 2 passed through `NAME_LIST`). For every case with hits, assert stdout contains neither the fixture's find nor its line's text.
  - A commit adding `notes.md` with `Examplesite` on line 2: exit 1, `commit <sha9>, notes.md, line 2: a machine name from the name list; write its alias, Qorvanelte`.
  - `EXAMPLESITE`: alias `Qorvanelte` with ` (match the case of the text)`; `examplesite`: alias `qorvanelte` with no note.
  - A later commit removing the name: still exit 1, reported under the first commit.
  - A message hit; an author email whose host part is `zorb`: `commit <sha9>, author: a machine name ...`.
  - A file named `Examplesite.txt`: `commit <sha9>, the path of the file with object <sha>`; the name appears nowhere in stdout.
  - Rename (`git mv`) of a clean file to a name path: reported. A file holding a name at the base and deleted on the branch: exit 0 locally.
  - A merge commit on the branch whose second parent brings a file holding `Zorb`: reported.
  - A binary blob (PNG signature then `'/home/' + 'bob'`): reported with `--fixed-only`.
  - `--pr` with a localhost forge: title `About Zorb`, body `null`: `PR title: a machine name ...`, exit 1. Body `See [this](https://e.test/Example%20site)` on line 1, `&nbsp;` and backticks elsewhere: `PR description, line 1: ...`. A file at the base holding a name is reported as `<file>, line N` from the tree. No `FORGEJO_TOKEN`, or HTTP 500: exit 2.
  - No list and no `--fixed-only`: exit 2. `NAME_LIST` malformed: exit 2, message naming a line and no row content. Empty `NAME_LIST`: exit 2. `--fixed-only` with `--pr`: exit 2.
  - `--push`: a fast-forward reads the new commits; a forced push and an all-zeros `<before>` read the tree only and say so; a shallow clone exits 2.
  - `--text <file>` with a name on line 3: `<file>, line 3: ...`.
  - The last line matches the format, with the digest line when a list is given.

- [ ] **Step 2: Run** `node --test scripts/check-names-and-paths.test.mjs`. Expected: FAIL.

- [ ] **Step 3: Implement `scripts/check-names-and-paths.mjs`** as specified above; the API call is `GET ${FORGE}/api/v1/repos/${REPO}/pulls/${N}` with `Authorization: token ${FORGEJO_TOKEN}`, as `fetchPull` in `scripts/forge-commit-message.mjs`.

- [ ] **Step 4: Run** the tests. Expected: PASS.

- [ ] **Step 5: Hand-mutate.** Scan only the head commit; skip identities; print the matched text in one line; treat a forced push as a fast-forward. Each time at least one test fails. Restore.

- [ ] **Step 6: Commit** `git add scripts/check-names-and-paths.mjs scripts/check-names-and-paths.test.mjs && git commit -m "Scan a pull request, a push or a checkout for names and paths"`

### Task 5: The workflow, the gate and the docs

**Files:**
- Create: `.forgejo/workflows/names-and-paths.yml`
- Modify: `scripts/ci-changes.mjs`, `scripts/ci-changes.test.mjs`, `scripts/check-all.sh` (after the comment guard block), `docs/ci.md` ("The workflows that are not jobs", and a new section after "The comment guard"), `AGENTS.md` ("Build and test")

**Interfaces:**
- Consumes: the three CLIs (Tasks 3 and 4).

- [ ] **Step 1: Write the failing test** in `scripts/ci-changes.test.mjs`'s path table: `scripts/check-names-and-paths.mjs`, `scripts/name-match.test.mjs`, `scripts/name-list.mjs`, `scripts/name-entities.mjs` and `.forgejo/workflows/names-and-paths.yml` each need `NONE`. Run `node --test scripts/ci-changes.test.mjs`. Expected: FAIL (they need `ALL` today).

- [ ] **Step 2: Add the rule** `{ pattern: /^(scripts\/(check-names-and-paths|name-list|name-match|name-entities)(\.test)?\.mjs|\.forgejo\/workflows\/names-and-paths\.yml)$/, rust: false, web: false }` with a comment saying the `names-and-paths` workflow runs these tests itself. Run the test. Expected: PASS.

- [ ] **Step 3: Write `.forgejo/workflows/names-and-paths.yml`.** A header comment in `pr-title.yml`'s manner: why it is a workflow of its own (it must run on `edited`), why it has no `paths:` filter (a required check reports on every pull request), and that it cannot stop a pushed branch from being published. Then:
  - `on: pull_request: types: [opened, edited, reopened, synchronize]` and `push: branches: [main]`; `concurrency: group: names-and-paths-${{ github.event.pull_request.number || github.sha }}`, `cancel-in-progress: true`.
  - Job `check`: `runs-on: docker`, `timeout-minutes: 10`, `container: image: node:26-trixie`.
  - Steps: the checkout block every workflow here uses; for a pull request, the moved-head check of `ci.yml`'s `changes` job and a full fetch of the head and `FORGEJO_BASE_REF` (its 50/500/5000 deepening can leave out a merged side); for a push, a full `git fetch -q origin "$FORGEJO_REF"` as `merge-message.yml` does; `node --test scripts/name-match.test.mjs scripts/name-list.test.mjs scripts/check-names-and-paths.test.mjs`; then `node scripts/check-names-and-paths.mjs --pr "$PR_NUMBER" --base "refs/remotes/origin/$FORGEJO_BASE_REF"` or `--push "$BEFORE" "$AFTER"`, with `NAME_LIST: ${{ secrets.NAME_LIST }}` and `FORGEJO_TOKEN: ${{ secrets.FORGEJO_TOKEN }}` in the scan step's `env` only.

- [ ] **Step 4: Add the gate step** to `scripts/check-all.sh` after the comment guard: with no `node`, `note_skip "the names-and-paths check (node not on PATH)"`; else `run node --test` on the three test files, then `run node scripts/check-names-and-paths.mjs` when `TAIYAKU_NAME_LIST` is set, otherwise `run node scripts/check-names-and-paths.mjs --fixed-only` and `note_skip "names from the name list (TAIYAKU_NAME_LIST unset)"`.

- [ ] **Step 5: Write the docs.**
  - `docs/ci.md`, "The workflows that are not jobs": a paragraph on `names-and-paths.yml` in the manner of the `pr-title.yml` one, naming its status `names-and-paths / check (pull_request)` as a required check.
  - `docs/ci.md`, a new section `## The names-and-paths check` after the comment guard's: why the list is a secret and not committed or hashed; what each run scans; the fixed rules and why there is no address-range rule; what it cannot do (the spec's non-goals); keeping the list in step (`name-list.mjs build`, `digest`, `push`, with `<table>`-style placeholders); and reading a failure (fix the commit that brought the text in, or edit the PR text; force-push; `--text` for a draft description).
  - `AGENTS.md`, "Build and test": one bullet: `TAIYAKU_NAME_LIST` points at a local file holding the name list (docs/ci.md, "The names-and-paths check"); without it the gate checks home paths and tailnet hosts only and reports the names NOT MEASURED; a red `names-and-paths` check is fixed in the commit or PR text it names, never by a later commit.

- [ ] **Step 6: Check the branch against itself.** Run `node scripts/check-names-and-paths.mjs --fixed-only`, `node scripts/check-comments.mjs`, `node --test scripts/ci-changes.test.mjs scripts/name-match.test.mjs scripts/name-list.test.mjs scripts/check-names-and-paths.test.mjs` and `git diff --check origin/main`. Expected: exit 0 from each, and no hit in any file this branch adds.

- [ ] **Step 7: Commit** `git add -A .forgejo/workflows/names-and-paths.yml scripts docs/ci.md AGENTS.md && git commit -m "Run the names-and-paths check in CI and the gate, and document it"`

### Task 6 (controller only): the real list

Not for a subagent: it uses the name list.

- [ ] **Step 1:** Draft the extras file and an allowed-extra file in the lane's state directory; Davey checks the extras.
- [ ] **Step 2:** `node scripts/name-list.mjs build --table <table> --allowed <reference allowed list> --allowed <allowed-extra> --extras <extras> --out <list>`, then `digest <list>`.
- [ ] **Step 3: Parity.** A scratch repo with `main`'s tree as one commit: the reference and `check-names-and-paths.mjs --push 0000000000000000000000000000000000000000 HEAD` both report no hit. A second scratch repo, never pushed, holds the list's names in every form Task 2 tests: the two report the same (file, line, name) set.
- [ ] **Step 4:** With `TAIYAKU_NAME_LIST=<list>`, scan `main`, every open pull request's branch, every local lane and this branch. Each hit is fixed in its lane or given an allowed-extra row with a reason.
- [ ] **Step 5:** The full gate with `TAIYAKU_NAME_LIST` set; quote its last line.

### Task 7 (controller only): secret, pull request, required check

- [ ] **Step 1:** With Davey's go, `node scripts/name-list.mjs push <list>`; its digest line equals the one from Task 6, Step 2.
- [ ] **Step 2:** Whole-branch review of `origin/main..HEAD`; tell Davey what it found before opening the pull request.
- [ ] **Step 3:** The lanes guide's pre-push checks (`git log -p origin/main..HEAD` read, the grep for local details, `git push --dry-run`), then push and open the pull request, title `Add a CI check for names from a local list, home paths and tailnet hosts`. Its `names-and-paths` run is the workflow's first: green, and its digest line equals the local one.
- [ ] **Step 4:** After the merge, with Davey's go, add `names-and-paths / check (pull_request)` to `main`'s protection beside the seven contexts there now.
- [ ] **Step 5:** Add a line on the check and `--text` to the lanes guide; update the handoffs.
