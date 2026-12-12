# Vitest 5 upgrade (O844) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `web/`'s test toolchain moves from Vitest 4.1.10 to Vitest 5.x, whose `@vitest/coverage-v8` keeps a file's `startOffset` across merged V8 records, so the per-file coverage floor stops failing at random (O844); every test passes on 5.x, Firefox included, with no assertion weakened.

**Architecture:** the branch already holds the 5.1.2 bump, the Labeller import fix and the trial's `frameBox()` change. Task 1 settles the version on Firefox. Tasks 2 and 3 fix the two harness behaviours 5.x changed: `page.viewport` now resizes the Playwright page and writes CSS variables that size the test frame, so a size a drag wrote on the frame outlives a later `page.viewport`, and a DevTools override sent before a `page.viewport` is replaced by Playwright's own. Task 4 settles the load-only failures, Task 5 the housekeeping, Task 6 the proof and the figures, Task 7 the record and the gate.

**Tech Stack:** Vitest 5 (`vitest`, `@vitest/browser`, `@vitest/browser-playwright`, `@vitest/coverage-v8`), Playwright, pnpm 11.3.0, Node 26 (CI `node:26-trixie`), biome, `tsc -b`.

**Spec:** the owner's rulings, `/home/davey/.local/state/agents/taiyaku/o844-coverage-offset/rulings.md` (decided; not reopened), and the handoff beside it, whose "Checks that prove it" is binding. Background, with its unverified figures: `vitest5-trial-report.md` in the same directory.

## Owner rulings (2026-12-12)

1. Upgrade the Vitest family to 5.x rather than patch 4.1.10, starting from the trial branch (now `o844-vitest5`).
2. Firefox crashes on 5.1.2: try Playwright 1.66 with 5.1.2 first. If Firefox still crashes, pin 5.0.5 and rerun everything on it. **Keep the Firefox tests.**
3. Keep the `frameBox()` change: it sizes the test frame rather than the browser window. Fix the 8 glide failures that remain.

## Global Constraints

- **Where.** Worktree `/home/davey/projects/taiyaku/.claude/worktrees/o844-vitest5` (`$W` below), branch `o844-vitest5`. Use `git -C $W`, `pnpm -C $W/web` and absolute paths: `cd` is zoxide here. Where a command needs its cwd (only `check-all.sh`), use `builtin cd $W &&`. The shell is zsh with noclobber: start a log with `>|`.
- **Paths outside the repo.** `$S` = `/home/davey/.local/state/agents/taiyaku/o844-coverage-offset`. Logs go to `$S/scratch/plan-run/t<N>/`. Retained evidence goes to `$S/evidence/`. Read the trial's logs in `$S/scratch/vitest5-trial/` and the 5c lane's `~/.local/state/agents/taiyaku/content-chapters-5c/task11-filmstrip/`, and delete nothing in either.
- **Versions.** Every task after Task 1 runs on the versions Task 1 settles. pnpm 11.3.0. CI and the Dockerfile run `pnpm install --frozen-lockfile`, so the lockfile must pass it.
- **No assertion weakened.** No deleted or loosened `expect`, no wider tolerance, no longer timeout or poll, no `.skip`, no `retry`, no `exact: false` added. A fixture check ("The fixture tells: …") may be added. Where a test's meaning changes, hand-apply the defect it names, watch it fail, report the message, restore. This is a required, reported step.
- **A log per run.** Each log's first lines are `date -u`, `git -C $W rev-parse --short HEAD` and `cat /proc/loadavg`. Run Vitest with `--reporter=default`: under Claude Code it otherwise picks its `agent` reporter, which hides a passing test's output. `echo "exit=$?"` goes on its own line after the command, never after a `;`, never through a pipe.
- **Low load** means a 1-minute load average of 16 or less (32 cores) when the run starts, recorded in the log. Wait up to 30 minutes for it; past that, park the run and report it rather than burning the wait. One browser run at a time on this machine.
- **The browser project.** Files are named by path from `web/`. The instance names are `browser (chromium)`, `browser (chromium, scrollbars shown)`, `browser (webkit)`, `browser (firefox)` (`web/vite.config.ts`, the `browser` project's `instances`). One file in Chromium: `pnpm -C $W/web exec vitest run --project 'browser (chromium)' tests/<File>.browser.test.tsx --reporter=default`. The whole project: `pnpm -C $W/web run test:browser --reporter=default`. Before believing a red run with import or connection errors and no failed assertion, check `coredumpctl list --since <start>` for a renderer crash (memory: taiyaku-browser-gate-chromium-crash).
- **A throwaway probe** is a file `web/tests/zz-o844-probe.browser.test.tsx`. It reports by throwing `new Error('PROBE ' + JSON.stringify(...))`, since a passing browser test's console output may not print. It is deleted before the task's commit and never committed.
- **After every edit:** `pnpm -C $W/web run lint` and `pnpm -C $W/web run typecheck` (`tsc -b`) both exit 0, with the one known `admin.css` warning and no other.
- **Comments say why** (AGENTS.md): no history, no measurements, no "Vitest 4 did …". Measurements go in `docs/notes.md`.
- **Notes.** Each task adds its paragraph to one new `docs/notes.md` section, appended at the end: `## O844: Vitest 5 and the coverage offset (2026-12-12)`. Task 1 creates it. Every figure written there is a claim the claim check must verify: write the few the task names, each from a log in `$S/scratch/plan-run/` or `$S/evidence/`.
- **Base tree.** Where a task needs main on 4.1.10 (Tasks 1, 4 and 6), it uses a detached worktree of the branch's merge base at `$S/scratch/main-base`. Create it once: `git -C $W worktree add --detach $S/scratch/main-base $(git -C $W merge-base HEAD origin/main)`. Copy the wasm package in with `cp -a $W/crates/taiyaku-wasm/pkg $S/scratch/main-base/crates/taiyaku-wasm/`, after `git -C $W diff --quiet <base> HEAD -- crates Cargo.lock` exits 0. Then `pnpm -C $S/scratch/main-base/web install --frozen-lockfile --prefer-offline`. Never edit it, and never remove it (close-out does that). If a rebase moves the merge base, add another at `$S/scratch/main-base-<short sha>` the same way.
- **Rebase, never merge main.** If `origin/main` moves, `git -C $W rebase origin/main` before Task 6. A lockfile conflict is resolved by taking main's `web/pnpm-lock.yaml`, keeping the branch's `web/package.json` versions and running `pnpm -C $W/web install`.
- Commits are plain commits, never `--amend`. Do not push.
- New O-numbers come from the coordinator session (`taiyaku-pr-coordinator`). A task that finds something to file stops and says "ask the coordinator".

## Review Focus

1. **A two-drive test that passed on 5.x because its second drive never resized the frame.** reseat's "one column each way" and "a reversal 3 frames into a glide", the two no-column-change "what a frame reads" cases and `Library.continue.panel.follow` all drag twice in one test. After Task 2 their second drive starts where it asks; Task 2 runs every drag file and adds a fixture check where a wrong start would pass.
2. **Vitest 5's viewport cache.** A `page.viewport` to the size it last set sends nothing to Playwright but still writes the frame's variables. A fix that works only on a cache miss, or only on a hit, would pass most files. Task 2's harness test covers both, and Task 3's probe has a cache-hit control.
3. **A DevTools override replaced without a sound.** Density or screen orientation set over CDP, then a `page.viewport` that puts Playwright's own metrics back. Task 3 adds a check, read after the draw or the turn, that the page still reports what the test set.
4. **The lockfile moving a production package.** The deploy builds the renderer from the same lockfile. Task 1 compares `pnpm ls --prod` before and after.
5. **A per-file coverage figure moving toward its floor.** CI's runner measures a little worse than this machine. Task 6's table gives each moved file's margin to its floor.

---

### Task 1: Settle the version on Firefox (ruling 2)

**Files:** `web/package.json` (`devDependencies`), `web/pnpm-lock.yaml`, `docs/notes.md` (new section).

**Interfaces:**
- Produces: the settled pair, one of: **A** Vitest `^5.1.2` + Playwright `^1.66.0`; **B** all four Vitest packages pinned to exactly `5.0.5` (no caret) + Playwright `^1.62.1`, main's; **B′** `5.0.5` + `^1.66.0`. Also a whole-browser-project failure list on that pair, which Tasks 2–4 work from.

- [ ] **Step 1: Bump Playwright.** Set `"playwright": "^1.66.0"` in `web/package.json` (1.66.0 is npm's `latest`). Run `pnpm -C $W/web install` into a log. Then `pnpm -C $W/web ls playwright playwright-core` must show 1.66.0 and no 1.62.1.
- [ ] **Step 2: Install its browsers.** `pnpm -C $W/web exec playwright install chromium webkit firefox`, into a log. They go to `~/.cache/ms-playwright`, where `check-all.sh` looks. Remove no older revision there: main's checkout and other worktrees still run Playwright 1.62.1.
- [ ] **Step 3: Run the Firefox instance alone, twice.** `pnpm -C $W/web exec vitest run --project 'browser (firefox)' --reporter=default`, one log per run. It passes when both runs exit 0, print `Test Files  4 passed (4)`, and print no `page crashed` or `VITEST_BROWSER_CONNECTION_CLOSED`. Compare the tally with `$S/scratch/vitest5-trial/v505-browser-firefox.log`'s `101 passed | 47 skipped (148)` and explain any difference.
- [ ] **Step 4: Decide.**
  - Firefox passes → **A**. Go to Step 5.
  - Firefox crashes → pin `vitest`, `@vitest/browser`, `@vitest/browser-playwright` and `@vitest/coverage-v8` to exactly `"5.0.5"` and put `playwright` back to `"^1.62.1"`: the pair whose Firefox run passed in the trial, and the smaller change. `pnpm -C $W/web install`, then Step 3 again. If it passes → **B**. If it fails, try `5.0.5` with `^1.66.0`; if that passes → **B′**. If none passes, stop and report to the controller. Firefox stays either way (ruling 2).
  - On B or B′, read 5.0.5's `@vitest/browser` orchestrator (`web/node_modules/@vitest/browser/dist/client/__vitest_browser__/orchestrator-*.js`) and `@vitest/browser-playwright`'s `viewport` command. Report whether they size the frame from `--viewport-width`/`--viewport-height` on `document.body` and call `page.setViewportSize` as 5.1.2 does. Tasks 2 and 3 assume they do.
- [ ] **Step 5: Check the install.** `pnpm -C $W/web install --frozen-lockfile` exits 0. `git -C $W diff origin/main --stat -- web/` lists only `package.json`, `pnpm-lock.yaml` and the two test files the trial changed. `pnpm -C <tree>/web ls --prod --depth Infinity` prints the same packages on the branch and on main (use the base tree, Global Constraints); report any difference. `pnpm -C $W/web ls vite` shows 8.2.1 on both.
- [ ] **Step 6: Run the whole browser project once, at low load,** into `t1/browser-all.log`. Expected failures are the trial's 12 (Account, Cover ×2, Libraries.shell, Library.continue ×2, Series.panel, reseat ×3, scrollKeeper ×2), or a subset; Firefox, WebKit and the scrollbars instance pass. List every failure by file and name in the report. A failure outside those 12 is not fixed here: report it, with its error, to the controller.
- [ ] **Step 7: Record it.** Create the notes section. One paragraph: the settled pair, and why (Firefox's page crashed at startup on 5.1.2 with Playwright 1.62.1, in the trial's `v5-browser-firefox-only.log`; what Step 3 showed). On B or B′, add a line that every later figure is on 5.0.5.
- [ ] **Step 8: Commit** `web/package.json`, `web/pnpm-lock.yaml`, `docs/notes.md`.

### Task 2: A drag's frame size gives way to a later `page.viewport` (6 glide failures)

**Files:** `web/tests/support/motion.ts` (`frameBox` and `dragged`, lines ~56–110), `web/tests/reseat.browser.test.tsx` (~1253 in "snaps when the number of covers changes", `sideways` ~1316, `DRIVES` and its `describe.each` ~680–790, "what a frame reads" ~1513–1560), `web/tests/scrollKeeper.browser.test.tsx` (`phoneAt`'s `turned` ~1443, ~2232), `web/tests/Library.continue.browser.test.tsx` (`scrolledThrough` ~940–1050), `web/tests/Series.panel.browser.test.tsx` (~820–880). Create `web/tests/support/motion.browser.test.tsx`.

**Interfaces:**
- Consumes: Task 1's settled versions.
- Produces: `sizeFrame(size: { width?: number; height?: number }): void` in `motion.ts`, replacing `frameBox(): HTMLElement`. It writes `--viewport-width` / `--viewport-height` (`<n>px`) on `window.parent.document.body`: the element Vitest 5's `page.viewport` writes them on, and whose values the test frame's `width: var(--viewport-width)` reads. A side left out keeps its size. It never touches the Playwright page. `dragged()` keeps its signature and calls `sizeFrame` once per step.

**Why, as read from the code (Step 1 proves it):** the six failing glide tests each run two drives in one test: a glide and a reduced-motion drive in `Library.continue` (×2) and `Series.panel`, two openings in reseat's "a second change 4 frames into a glide" (×2), and two grid counts in "reads as much per frame … across a column change". The first drive's drag writes `width: <n>px` on the iframe itself. That overrides the `var(--viewport-width)` Vitest 5 puts there (`orchestrator-*.js`, `createTestIframe`), so the second drive's `page.viewport` changes the variable and not the frame. The second drive starts at the first drive's last width: "no frame at 1280 px then 1200 px: 1200, 1200, …", Series.panel's `before: 5`, every reseat cover off by the same amount. On 4.1.10 the drag and `page.viewport` wrote the same element, so the later one won. Writing the size where `page.viewport` writes it restores that and keeps ruling 3: the test frame is sized, never the window. This is the one place the plan goes past the rulings' wording: `frameBox()`'s name and the element it writes change; what ruling 3 kept does not. Do not set the variables on the iframe element itself: a custom property set there overrides the inherited one, and the frame sticks again.

- [ ] **Step 1: Prove the cause.** In `Library.continue`'s "holds main's scroll through a glide", temporarily read `(window.frameElement as HTMLElement).style.width` and `innerWidth` just after the second `scrolledThrough`'s `drawn()` returns, and throw them as a probe. Expected: `"1200px"` and 1200. Report what it printed. If it is not that, stop and use superpowers:systematic-debugging before any fix.
- [ ] **Step 2: Write the harness test** in `web/tests/support/motion.browser.test.tsx`: "a size a drag gave the frame gives way to a later page.viewport, whether or not the size is Vitest's last". Assertions, each read after `frames(2)`: `page.viewport(1000, 700)`, then `dragged([{ width: 900 }])` → `innerWidth` 900. Then `page.viewport(1000, 700)` (Vitest's cached size) → 1000. Then `dragged([{ height: 500 }])` → `innerWidth` 1000 and `innerHeight` 500. Then `page.viewport(1100, 700)` (a new size) → 1100 × 700. Put the viewport back with `onTestFinished`, as `homePage.tsx` does. Run it alone (Global Constraints): it must FAIL on the trial's `frameBox` at the cache-hit step. Report the message.
- [ ] **Step 3: Implement `sizeFrame`** and change `dragged` and the four direct sites (reseat ~1253 and `sideways`, scrollKeeper `turned` and ~2232) to call it. Delete `frameBox` and its `onTestFinished` reset: a later `page.viewport`, which every drag file's helpers call at their next mount and at test end, puts the frame back. The doc comment says why the variables and not the frame's own style.
- [ ] **Step 4: Add the fixture checks a wrong start passes.** In reseat's `opened` (the `describe.each` over `DRIVES`), record `innerWidth === legs[0][0] - 2` beside `scrolled`, and expect it for both openings. In "what a frame reads", record `innerWidth === from` per grid in `drawn`'s tuple. `Library.continue` and `Series.panel` already fail on a wrong start ("no frame at …", `before: 6`), so they need none.
- [ ] **Step 5: Run.** The harness test alone, then each drag file alone in Chromium, at low load: `support/motion`, `Library.continue`, `Library.continue.panel.follow`, `Series.panel`, `reseat`, `scrollKeeper`. Expected: everything passes except scrollKeeper's two "keeps the cover at the top on its side, iOS landing at the top" (Task 3). A test that newly fails is a test that ran its second drive at the wrong width until now: find out what it shows (superpowers:systematic-debugging). Fix the harness or the fixture, never the assertion, or stop and report.
- [ ] **Step 6: Hand-apply the defect.** Make `sizeFrame` write the iframe's own `style.width` / `style.height` again. The harness test, the six glide tests and Step 4's checks must fail. Report each message, then restore.
- [ ] **Step 7: Record it.** A notes paragraph: what 5.x changed in how the test frame is sized, why the six failed, and what the harness does now. No figures beyond the trial's error text if quoted.
- [ ] **Step 8: Lint, typecheck, delete the probe, commit.**

### Task 3: Density and screen-turn overrides are sent after the page is sized (Cover ×2, scrollKeeper ×2)

**Files:** `web/tests/support/homePage.tsx` (`homePage`), `web/tests/Cover.browser.test.tsx` (`drawn` ~267, `atDensity` ~345, the density `it.each` ~369–380), `web/tests/scrollKeeper.browser.test.tsx` (`app` ~284, `phoneAt` ~1385–1460), `web/tests/support/motion.ts` (`screenTurns`'s doc comment), `web/tests/reseat.browser.test.tsx` (`upright`, `sideways`).

**Interfaces:**
- Consumes: `sizeFrame` (Task 2).
- Produces: `homePage({ …, sized?: () => Promise<void> })` and scrollKeeper's `app(width, path, height?, sized?: () => Promise<void>)`. Each awaits `sized` after its `page.viewport` and before the mount.

**What the trial did not prove:** that Vitest 5's `page.viewport` undoes an override sent over CDP. The suspected path is `setIframeViewport` in the orchestrator, which calls the `__vitest_viewport` command, which calls Playwright's `page.setViewportSize`. Playwright then sends its own `Emulation.setDeviceMetricsOverride`. The orchestrator skips that call when the size is the one it last set. Cover's density cases set the override and then mount through `homePage`, whose `page.viewport(1280, 844)` follows a size the case before restored. `phoneAt` calls `screenTurns()` and turns the screen before `app()`'s `page.viewport`. It also reads the page's size for every later turn at that moment, before the page has its size.

- [ ] **Step 1: Prove the cause with a probe** (Global Constraints), in Chromium. Case A: `page.viewport(800, 600)`, set `deviceScaleFactor: 2` over CDP at the current `Page.getLayoutMetrics` size, as `atDensity` does, then `page.viewport(1280, 844)` and read `devicePixelRatio`. Case B, the control: the same, but the second `page.viewport` is `(800, 600)`, the cached size. Case C: turn the screen to `landscape-primary` with `screenTurns()`, then `page.viewport` to a new size, and read `screen.orientation.type`. Also find the Playwright call in `web/node_modules/playwright-core/lib/` that sends `Emulation.setDeviceMetricsOverride` on `setViewportSize`, and name it. Expected if the trial is right: A gives 1, B gives 2, C gives a portrait type. If A gives 2, the cause is elsewhere: stop and use superpowers:systematic-debugging before any fix.
- [ ] **Step 2: Add the checks that would have caught it.** Cover's density case expects `devicePixelRatio` to equal the case's density, read after `drawn` returns, beside `picked` and `width`. scrollKeeper's `turned` expects `screen.orientation.type` to be the type it turned to, after the size lands. `phoneAt` expects the same after its first turn, and reseat's `upright` and `sideways` likewise. Give each a message ("the screen the page reports after the turn"). Run Cover and scrollKeeper alone: the new checks fail where Step 1 says they will. Report the messages.
- [ ] **Step 3: Fix by order.** Add the `sized` hooks (Interfaces). Cover's density case passes `() => atDensity(density)` through `drawn` to `homePage`. `phoneAt` moves `screenTurns()` and its first `turn()` into `app`'s `sized`, so they read and keep the page's real size. Do not lean on Vitest's viewport cache to keep an override; the hooks make the order explicit. Update `atDensity`'s and `screenTurns`'s comments: the override is sent after `page.viewport`, because a later one to a new size replaces it.
- [ ] **Step 4: Run** Cover, scrollKeeper and reseat alone in Chromium, at low load. All pass: Cover's 2×/3× pick `?w=512`/`?w=768` at 144 px, and every phone-turn case passes with its orientation check. The other `homePage` callers pass no hook and are left to the gate. If scrollKeeper's two still fail while their orientation checks pass, their cause is elsewhere: use superpowers:systematic-debugging, then fix within the constraints or stop and report.
- [ ] **Step 5: Hand-apply the defect.** Move `atDensity` back before `homePage`'s `page.viewport`, and `screenTurns()` back before `app()`. Step 2's checks and the four original failures must fail. Report the messages, then restore.
- [ ] **Step 6: Record it.** A notes paragraph: the cause as Step 1 showed it (cases A–C, Playwright's call), and the order the tests now keep.
- [ ] **Step 7: Lint, typecheck, delete the probe, commit.**

### Task 4: The load-sensitive failures, at low load

**Files:** none expected. `docs/notes.md` gets one paragraph. A fix, if one is needed, goes in the failing test's file or its support module.

**Interfaces:** consumes Task 1–3's tree.

The trial saw Account's "keeps focus on Change password, clicked, through its wait…" fail at load 139, Libraries.shell's "draws a save still out after a while as waiting… at 1280" fail at load 120 or more, and back.browser fail 3 tests in one run and pass in the next.

- [ ] **Step 1: Run each of `Account`, `Libraries.shell` and `back` alone in Chromium three times, at low load**, one log per run with the load at its start and end.
- [ ] **Step 2: Count the whole project.** If Task 1's or a later whole-project run started at low load and these three files passed there, cite it. Otherwise run the whole browser project once at low load.
- [ ] **Step 3: Decide.** All passing → no code change. If one fails at low load, run the same file three times in the base tree (Global Constraints) at low load. It fails there too → an old flake: stop and report ("ask the coordinator" for an O-number). It passes there → a 5.x change: find the cause with superpowers:systematic-debugging and fix it within the constraints, watching the fix's defect fail; or stop and report if the cause is not found.
- [ ] **Step 4: Record it.** One notes paragraph: what failed under what load in the trial, and what these runs showed. Give the load figures and pass counts; no others.
- [ ] **Step 5: Commit** (notes, and a fix if any).

### Task 5: Housekeeping

**Files:** `.gitignore` (~215–221), `web/vite.config.ts` (~147), `web/tests/support/located.ts` (~13–20), `web/tests/support/browser-setup.ts` (~18–21), `web/tests/srcHoldsNoTests.test.ts` (~11–17).

- [ ] **Step 1: Ignore `web/.vitest/`.** Replace the two 4.x entries, `web/tests/__screenshots__/` and `web/.vitest-attachments/`, with one `web/.vitest/` and a one-line why: Vitest writes failure screenshots and attachments there. The repository has no `toMatchScreenshot`, which is the only other writer of `__screenshots__`. Check: after a failing probe run, `git -C $W status --porcelain --ignored web/.vitest` lists it as ignored (`!!`) and `git status --porcelain` lists nothing under it.
- [ ] **Step 2: Comments that state a Vitest 4 behaviour.** Check each against the settled version's `dist`, then reword it as a present fact with no version history, or report it:
  - `vite.config.ts` ~147: `browser.provider` refuses a string. Read the settled `vitest` config resolution.
  - `browser-setup.ts` ~18: Vitest picks its `agent` reporter when it detects an agent. Grep the settled `vitest/dist` for the reporter default.
  - `located.ts` ~14: `@vitest/browser` names an element by its CSS generated content. Check with a probe: `userEvent.click` on a `PathWithBreaks` link. If it no longer times out, keep `byRole` and its call sites, and report to the controller: the helper's reason is gone, and removing it is out of this PR's scope.
  - `srcHoldsNoTests.test.ts`: the `statSync` filter's reason is Vitest 4's `__screenshots__/<file>/` directories beside a test, which 5.x no longer writes. Remove the filter, its comment and the imports it alone used. Run `pnpm -C $W/web exec vitest run --project node tests/srcHoldsNoTests.test.ts --reporter=default`: it passes.
- [ ] **Step 3: Sweep.** `rg -n "@vitest/browser/context|Vitest 4|vitest 4|4\.1\.10|vitest-attachments|__screenshots__" $W/docs $W/scripts $W/web $W/.forgejo $W/README.md`, leaving out `docs/superpowers/` and dated `docs/notes.md` sections and closed `status.md` rows. Those are history and stay as written. Then grep for Vitest `-t` patterns that span two name segments (a ` > ` inside the pattern, or a `describe` name followed by an `it` name), which 5.x matches differently. Report each hit and what was done. The `-t` at `ci.yml` 710 and 772 is a Docker tag.
- [ ] **Step 4: Lint, typecheck, commit.**

### Task 6: The proof and the figures

**Files:** `docs/notes.md` (the O844 section). Evidence in `$S/evidence/`.

**Interfaces:** consumes the rebased branch (Global Constraints) and the base tree.

- [ ] **Step 1: Move the replay into the evidence.** `mkdir -p $S/evidence`, then `mv` `replay-merge.mjs`, `raw-filmstrip-1.json` and `replay-merge.log` from `$S/scratch/vitest5-trial/` to `$S/evidence/`. Moving deletes nothing.
- [ ] **Step 2: Run it on both providers.** `node $S/evidence/replay-merge.mjs <dist> $S/evidence/raw-filmstrip-1.json`, once with `$W/web/node_modules/@vitest/coverage-v8/dist` and once with the base tree's. Each goes into `$S/evidence/replay-<version>.log`, with the command at its head. Expected on the settled provider: "209 then 0" and "209, 209, 0" give `[209]`. On 4.1.10 both give `[0]`. "0 only" gives `[0]` on both, which is what the provider does with a file no record carries an offset for. On B or B′ this is the required rerun on 5.0.5. If the settled provider gives 0 for "209 then 0", stop and report: the upgrade does not fix O844.
- [ ] **Step 3: Measure coverage on both trees.** `pnpm -C <tree>/web exec vitest run --project node --project jsdom --coverage --coverage.reporter=json --coverage.reporter=json-summary --coverage.reportsDirectory=$S/scratch/plan-run/t6/cov-<base|branch> --reporter=default`, at low load, one log each. If the base run gives `Filmstrip.tsx` 169/219 branches, it is O844's own flake: run it again and say so.
- [ ] **Step 4: Tabulate every file whose figures move.** Use a scratch Node script in `$S/scratch/plan-run/t6/`, never in the repo. Compare covered/total for statements, branches, functions and lines per file across the two `coverage-summary.json`s. Report the totals row and the file count on each side.
- [ ] **Step 5: Say why each row moves.** Diff each moved file's `statementMap` / `branchMap` / `fnMap` locations between the two `coverage-final.json`s and name the source constructs added or dropped. Then tie them to the mapper's change: `pnpm -C <tree>/web why ast-v8-to-istanbul` gives the version on each side, and its changelog or diff between them gives the change. **`App.tsx` 987 → 916 statements must be explained** (the trial's figure; re-measure it). If a file's covered count falls with no mapping change, a branch the old mapper counted as covered was falsely high, which the handoff allows. Say so for that file.
- [ ] **Step 6: Check the floors.** Give each moved file's margin to `scripts/coverage-floor.mjs`'s web floors (statements 91, branches 78, lines 92). If `Labeller.tsx` or `api.ts` moves, the "derived from" figures in `coverage-floor.mjs` (~143–146) and `docs/ci.md` (~1229–1230) move with it. Otherwise touch neither; the dated "lowest now (2026-09-12)" column stays as written. `node $W/scripts/coverage-floor.mjs` on the branch run's summary exits 0. The aggregate thresholds in `web/vite.config.ts` pass.
- [ ] **Step 7: Record it.** In the notes section: the replay (the two results above, and that the script, its input and its logs are in `$S/evidence/`), then the per-file table, before (main, 4.1.10) and after, one line of why per row. Only files whose figures move.
- [ ] **Step 8: Commit.**

### Task 7: The record and the gate

**Files:** `docs/status.md` (Open items preamble ~1526, the closed-list sentence ~1563, a new row between O843 and O845 ~2319, a new prose block after "**The PR that closes O851**" ~8472, the test-count paragraph ~185–188), `docs/notes.md`.

- [ ] **Step 1: File and close O844 in one edit** (the open-items ritual, both halves):
  - Row `| O844 | [x] | … | … | … |` between O843 and O845. What: "**Closed 2026-12-12 by the PR that opened it: …**", saying what this PR did (Vitest 5's provider keeps an earlier record's offset; the replay; the notes section by title), then *As filed:* the symptom (main's CI `web` job failing `web/src/Filmstrip.tsx branches 77.16% < 78%` on trees that change nothing in `web/`, green on a rerun, from 2026-12-08). Where: `web/package.json`'s Vitest family; `@vitest/coverage-v8`'s merge of a file's V8 records. Opened by: main's CI `web` job and local gates; opened and closed 2026-12-12. Escape every `|` inside the row as `\|`, and check the row has exactly six unescaped `|`.
  - Preamble count word "Six hundred and forty-one" → "Six hundred and forty-two". "Three hundred and ninety-five are now closed" → "ninety-six", with O844 placed between O837 and O851. "leaving two hundred and forty-six" and "What remains: the two hundred and forty-six" stay.
  - A prose block after the O851 closing block: "**The PR that opens and closes O844**, on 2026-12-12, …" and its bullet, shaped like O852's.
  - The sweep: `grep -c '^| O[0-9]' docs/status.md` gives 642, `grep -c '^| O[0-9]* | \[x\]' docs/status.md` gives 396, and `grep -n -A1 '^What remains:'` still reads two hundred and forty-six. `rg -n "O844" $W/docs $W/web $W/scripts` and read every hit.
- [ ] **Step 2: The test counts.** `pnpm -C $W/web exec vitest run --project node --reporter=default` and `--project jsdom`, one log each. The status sentence's 2,381 and 4,608 (and 6,989) must match. Take the browser project's passed count from the gate's browser run (Step 3), against "three thousand five hundred and one". Change a figure only if the run says otherwise, and say why in the notes: Task 2's harness test adds Chromium tests. None of these figures is gated.
- [ ] **Step 3: The full local gate, at low load:**
  `builtin cd $W && env -u TAIYAKU_CORPUS -u TAIYAKU_MATCH_LIBRARY CARGO_TARGET_DIR=$S/scratch/target NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| $S/evidence/gate.log 2>&1`
  then, on its own line, `echo "exit=$? at $(git -C $W rev-parse --short HEAD)" >| $S/evidence/gate.exit`. Never pipe it. It passes on exit 0 and the literal line `all green` in the log. `all green, except NOT MEASURED:` is not a pass: no Playwright browsers, or no `web/node_modules`. Quote the line. A red browser stage gets the crash and load checks (Global Constraints) and one whole-project rerun at lower load before it is read as the branch's. Report the first red run too.
- [ ] **Step 4: Commit** (status, notes). Report the head SHA and the gate log path for the coordinator's slot request.

---

## Closing (the controller, not an implementer task)

1. **Whole-branch review** of `git -C $W diff origin/main...HEAD`, every commit included, against this plan's Review Focus and the rulings. Findings go to Davey before the PR opens.
2. **Claim check** of the status row and prose block, the notes section, every comment the branch adds, and the PR body. The PR body goes in pass 1. Later passes cover the correction commit plus the PR body.
3. **Push and CI.** Push the branch for CI. CI runs `pnpm install --frozen-lockfile`, lint, typecheck, `test:coverage`, the per-file floor and the Docker build. It does not run the browser project, so the local gate stays the only browser evidence.
4. **PR** on forge.daveynet.xyz through the gitea MCP. The title plus " (#N)" fits in 72 columns. A short body, one line per paragraph, no attribution. Ask `taiyaku-pr-coordinator` for the slot with the head SHA and `$S/evidence/gate.log`; it merges with `forge-merge`.
5. **Close-out**, with Davey's approval of the exact paths: `git -C $W worktree remove $S/scratch/main-base`, and `$S/scratch/`. Keep `$S/evidence/` and the handoff.
