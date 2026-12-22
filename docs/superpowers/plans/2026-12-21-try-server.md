# Try servers Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One command that serves a branch over the tailnet, already signed in, with the branch's name in the tab and in the build's label.

**Architecture:** `scripts/try-server.mjs` builds the worktree, copies a library, starts `taiyaku serve` on a private loopback port and puts `scripts/try-proxy.mjs` in front of it. The proxy holds the session; `tailscale serve` publishes the proxy. The label is a Vite environment variable read by two web files.

**Tech Stack:** Node 26 with no new dependency (`node:http`, `node:sqlite`, `node:test`), React and Vitest in `web/`, the `tailscale` CLI.

**Spec:** [2026-12-21-try-server-design.md](../specs/2026-12-21-try-server-design.md)

## Global Constraints

- Nothing under `crates/` changes.
- With `VITE_TAIYAKU_TRY` unset, every title and label is exactly what it is now.
- The source library is only ever read with a file copy, never opened with SQLite.
- No home path, machine name or tailnet hostname in a file or commit message: `node scripts/check-names-and-paths.mjs --fixed-only` passes. Tests and docs name the tailnet host `desk.example`.
- Say "directory", never "folder". Comments say why, never history (`scripts/check-comments.mjs`).
- Commit messages are plain sentences with no `feat:` prefix and no attribution lines.
- Before trusting a new test, apply the defect it names by hand and watch it fail.

## Review Focus

- **Two servers open in one browser.** Each stays signed in whatever `taiyaku_session` the browser sends. (Task 2, test 1)
- **The script is stopped by SIGTERM**, as an agent's harness does. The tailnet port, the server and `running.json` are all gone. (Task 3, step 7)
- **A page turned before its image arrives.** The proxy drops the request to `serve` too, rather than reading the rest. (Task 2, test 7)
- **The same name started twice.** The second run stops and gives the first one's address, rather than serving one copy from two processes. (Task 3, test 5)
- **A server that is not this script's on the wanted port**, on loopback or in `tailscale serve`. The script takes the next port and leaves that one alone. (Task 3, test 3)

---

### Task 1: The label in the tab and the sidebar

**Files:**
- Create: `web/src/tryLabel.ts`
- Modify: `web/src/title.ts:18`, `web/src/VersionLabel.tsx` (`labelOf`)
- Test: `web/tests/title.test.ts`, `web/tests/VersionLabel.test.tsx`

**Interfaces:**
- Produces: `tryLabel(): string`, the value of `import.meta.env.VITE_TAIYAKU_TRY`, or `''`. Read on each call, so a test can stub it.

- [ ] **Step 1: Write the failing tests.** In `title.test.ts`, with `vi.stubEnv('VITE_TAIYAKU_TRY', 'library-groups')` and `vi.unstubAllEnvs()` after each:

```ts
expect(documentTitle('Library')).toBe('[library-groups] Library — taiyaku')
expect(documentTitle(undefined)).toBe('[library-groups] taiyaku')
```

In `VersionLabel.test.tsx`, with the same stub, through `shellAt('/')`:

| `about` answers | text | `aria-label` |
|---|---|---|
| `ABOUT` | `library-groups · 5ee5159` | `About, library-groups, build 5ee5159` |
| `DIRTY_BUILD` | `library-groups · 5ee5159*` | `About, library-groups, build 5ee5159, with uncommitted changes` |
| `UNKNOWN_BUILD` | `library-groups · unknown build` | `About, library-groups, unknown build` |

- [ ] **Step 2: Watch them fail.** `pnpm -C web exec vitest run --project node --project jsdom --reporter=default tests/title.test.ts tests/VersionLabel.test.tsx`. The new cases fail on the missing name; the existing ones pass.
- [ ] **Step 3: Implement** `tryLabel`, then use it in `documentTitle` and `labelOf`. Update both files' doc comments to say what the name is for.
- [ ] **Step 4: Watch them pass**, with the same command, the existing cases unchanged. Then `pnpm -C web run typecheck` and `pnpm -C web run lint`.
- [ ] **Step 5: Commit:** "Name a try server's branch in the tab and the build label".

### Task 2: The proxy that holds the session

**Files:**
- Create: `scripts/try-proxy.mjs`, `scripts/try-proxy.test.mjs`
- Modify: `scripts/check-all.sh` (after the commit-message script's tests, same shape), `.forgejo/workflows/ci.yml` (a step after "Test the commit-message script")

**Interfaces:**
- Produces:
  - `hostsFor(port, tailnetName) → Map<string, 'http' | 'https'>`: `localhost:<port>` and `127.0.0.1:<port>` to `http`, and `<tailnetName>:<port>` to `https` unless `tailnetName` is `null`.
  - `signer({ upstream, name, password }) → () => Promise<string>`: `POST /api/session` to `127.0.0.1:<upstream>` with `Origin: http://127.0.0.1:<upstream>` (without it `serve` answers 403), returning the token from `Set-Cookie`. Anything but 204 throws with the status.
  - `startProxy({ port, upstream, hosts, signIn }) → Promise<http.Server>`, listening on `127.0.0.1`. `signIn: null` is `--login`.

Rules the tests pin, in order of application:

1. A `Host` not in `hosts` gets 403 and never reaches the upstream.
2. `Host`, `Origin` and the body pass unchanged. `X-Forwarded-Host` is set to `Host` and `X-Forwarded-Proto` to its scheme in `hosts`, replacing whatever came. `X-Forwarded-For` passes as it came.
3. With `signIn` and no `Authorization`: the request's `taiyaku_session` is replaced by the proxy's, other cookies are kept, and `taiyaku_session` is dropped from the answer's `Set-Cookie` lines and no other is.
4. A 401 to a request that carried the proxy's session forgets that token. A GET or HEAD is then sent once more with a new one; any other method gets the 401.
5. Requests that need a token at the same time share one sign-in.

- [ ] **Step 1: Write the failing tests** against a `node:http` stand-in upstream that records what it receives:
  1. `replaces another server's session and keeps the other cookies`: sent `taiyaku_display=d; taiyaku_session=other`, the upstream sees `taiyaku_display` as `d` and `taiyaku_session` as the proxy's token.
  2. `keeps the session cookie out of the answer`: the upstream sets `taiyaku_session` and `x=1`; only `x=1` arrives.
  3. `leaves a request with its own credentials alone`: `Authorization` and `Cookie` arrive as sent, and `signIn` is not called.
  4. `refuses a host it was not given`: `Host: evil.example:<port>` gets 403, with no request upstream.
  5. `says which origin the browser used`: the tailnet host gives `https`, localhost `http`, over a forged `X-Forwarded-Proto` and `X-Forwarded-Host`.
  6. `signs in again when its session has ended`: a GET answered 401 once then 200 arrives as 200, with two sign-ins; a POST answered 401 arrives as 401 and is sent once; ten GETs at once cause one sign-in.
  7. `drops the upstream request when the browser goes away`: the upstream sees its response close before it has finished writing.
  8. `adds nothing under --login`: with `signIn: null`, `Cookie` and `Set-Cookie` pass both ways unchanged.
  9. `answers 502 when the server is not there`.
- [ ] **Step 2: Watch them fail:** `node --test scripts/try-proxy.test.mjs`, on the missing module.
- [ ] **Step 3: Implement.** Stream with `stream.pipeline`; never buffer a body. Build the answer's headers from `rawHeaders` so repeated lines survive.
- [ ] **Step 4: Watch them pass**, then break rules 1, 3 and 4 by hand one at a time and watch tests 4, 1, 2 and 6 fail.
- [ ] **Step 5: Add the gate and CI lines**, both running `node --test scripts/try-proxy.test.mjs`.
- [ ] **Step 6: Commit:** "Add a proxy that signs a try server in".

### Task 3: The command

**Files:**
- Create: `scripts/try-server.mjs`, `scripts/try-server.test.mjs`
- Modify: `scripts/check-all.sh` and `.forgejo/workflows/ci.yml` (add the file to Task 2's lines), `web/README.md` (a section "Trying a branch on a server" after "Signing in against a development server"), `AGENTS.md` ("Build and test", one bullet)

**Interfaces:**
- Consumes: Task 1's `VITE_TAIYAKU_TRY`; Task 2's `hostsFor`, `signer` and `startProxy`.
- Produces, exported for the tests:
  - `nameFrom(branch) → string`
  - `firstPort(name) → number`: 4500 plus the first four bytes of the name's SHA-256, big-endian, modulo 400.
  - `choosePort(name, { listening, published }) → number`: `listening` is a `Set` of loopback ports in use, `published` a `Map` from tailnet port to its target. Walks up from `firstPort`, from 4899 back to 4500, past a port that is listening or published to anything but `http://127.0.0.1:<same port>`. That one exception is an entry a killed run left behind. Throws when all 400 are taken.
  - `prepareCopy({ source, dir, fresh }) → Promise<boolean>`: true when it made a new copy.
  - `runningAs(dir) → { pid, url } | null`: `running.json`'s content while that process is alive.

- [ ] **Step 1: Write the failing tests:**
  1. `names a server after its branch`: `library-groups-web` stays; `Fix/O768 extras` becomes `fix-o768-extras`; `--x--` becomes `x`; `HEAD` and `''` throw, asking for a name.
  2. `gives a name the same port each time`, inside 4500–4899.
  3. `passes over a port something else has`: listening; published to another target; and published to its own number while not listening, which it takes.
  4. `copies the library without opening it`: the source's bytes and mtime are unchanged and no file appears beside it; a non-empty `-wal` is copied too; a second call without `fresh` leaves a changed copy alone; with `fresh` it replaces it and removes the old `-wal` and `-shm`.
  5. `says when the name is already running`: a live pid gives its address, a dead one `null`.
- [ ] **Step 2: Watch them fail:** `node --test scripts/try-server.test.mjs`.
- [ ] **Step 3: Implement the exported functions** and watch the tests pass. Import `node:sqlite` and `web/scripts/build-renderer.mjs` inside the functions that use them, so the tests need no `web/node_modules`.
- [ ] **Step 4: Implement the command**, in this order:
  1. Stop with a clear message when neither `--db` nor `TAIYAKU_TRY_DB` is set, `web/node_modules` is missing, or `runningAs` finds a run.
  2. Build: `scripts/build-wasm.sh` if `crates/taiyaku-wasm/pkg` is missing; `cargo build --release -p taiyaku-cli`, then copy the binary from `cargo metadata`'s `target_directory` so a later build cannot replace a running one; then `buildRenderer(<dir>/dist, <dir>/dist-renderer)` with `NODE_ENV=production` and `VITE_TAIYAKU_TRY=<name>` set before the import.
  3. For a new copy only: `taiyaku library user password <admin> --db <copy>` with `pw` twice on stdin, where `<admin>` is `SELECT name FROM user WHERE role = 'admin' ORDER BY id LIMIT 1`; then `UPDATE root SET paused_at = COALESCE(paused_at, datetime('now')), keeps_documents = 0`. The password command runs first because it migrates the copy.
  4. Start `serve --db … --cache … --web <dir>/dist --addr 127.0.0.1:0 --trusted-proxy 127.0.0.1 --insecure-cookies` plus the flags after `--`, and read its port from `taiyaku serve listening on http://…` on stderr.
  5. Start the proxy; sign in once before printing anything, so a changed password fails here with advice to use `--fresh`.
  6. `tailscale serve --bg --https=<port> http://127.0.0.1:<port>`. The hostname is `Self.DNSName` from `tailscale status --json`, without its last dot; the published ports are the `Web` entries of `tailscale serve status --json`.
  7. Write `running.json` and print the name, both addresses, the account and password, and the copy's directory.
  8. On SIGINT, SIGTERM, SIGHUP or `serve` ending: `tailscale serve --https=<port> off`, stop `serve`, remove `running.json`, exit. Never touch another port's entry, and never call `tailscale serve reset`.
- [ ] **Step 5: Write the docs.** `web/README.md`: the command, `TAIYAKU_TRY_DB`, `--fresh`, `--login`, the flags after `--`, that the source must be a library no server has open, that Scan in a try server still reaches the real directories, that anyone on the tailnet is signed in, and the spec's two limits. `AGENTS.md`: serve a branch for someone to try with `scripts/try-server.mjs` (link the section), and stop it by its pid.
- [ ] **Step 6: Record the state before the real run:** `tailscale serve status --json` to a scratch file, and the source library's SHA-256 and mtime.
- [ ] **Step 7: Run it for real**, two at once under the names `try-one` and `try-two`, on a copy of the test library. Check each, and report it with its output:
  - Both tailnet addresses open in one Firefox profile with no sign-in, and both still work after reloading each in turn.
  - The tab and the label read `try-one` and `try-two`.
  - A page turn saves: its `PUT` answers 2xx through the tailnet address.
  - The first HTML of `/` on a second load is server-rendered with one server open, and the same request with another `Host` gets 403.
  - Sign out shows the sign-in screen, and a reload is signed in again.
  - `--login` asks for the password.
  - After SIGTERM to each, `tailscale serve status --json` equals step 6's file, neither `serve` runs, and the source's digest and mtime are unchanged.
- [ ] **Step 8: Commit:** "Add a command that serves a branch to try".

### After the tasks

- [ ] Run `scripts/check-all.sh` with its output in a log file, and quote its last line.
- [ ] Review the whole branch diff against `origin/main` and report the findings before any PR is opened.
- [ ] After the merge, replace the hand-written serving recipe in this project's agent memory with the command.
