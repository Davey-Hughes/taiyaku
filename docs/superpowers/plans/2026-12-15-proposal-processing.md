# Proposal Processing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep proposals current and steady during imports, and apply accepted decisions automatically with visible, recoverable progress.

**Architecture:** A SQLite record tracks accepted decisions and the last completed batch. One server worker applies the live rules to recorded facts, then publishes the result in the admin scan feed. React uses that shared feed for inbox refresh and progress independent of the expanded row.

**Tech Stack:** Rust, rusqlite, Axum/Tokio, React 19, TypeScript, CSS, Vitest and Playwright.

**Spec:** [Proposal feedback during imports](../specs/2026-12-15-proposal-processing-design.md)

## Global Constraints

- Admin browser actions only. Preserve CLI behavior, badge threshold, validation, paused directories, manual edits and reader data.
- Use `LibraryJob` → working connection → cross-process derive lease, then `derive_with` with `Documents::Reconcile`. Never rescan directories or replace the rules.
- A decision can answer multiple proposals. Count decisions. Neither a preview nor completion proves a particular volume joined.
- Use “directory” in copy. Keep changes in `proposal-processing`; no new dependencies. For each task run its checks red, then green, and hand-mutate the named defect before trusting each new regression test. Commit only its files.

## Review Focus

1. A queue write failure after writing a rule rolls back acceptance too (Task 1).
2. An accept arriving as the worker goes idle cannot be stranded (Task 2).
3. A late preview for an old library state cannot enable Accept for an edited draft (Task 3).
4. A refusal wrapping on a phone remains readable without covering the action (Task 4).
5. A batch finishing between polls remains visible without replaying old successes on reload (Task 5).

---

## Shared contract and ownership

- Task 1 owns `taiyaku-library` persistence. Task 2 owns `taiyaku-serve` coordination and HTTP. Tasks 3–5 own web refresh, layout and status respectively. Task 6 owns the guide, counts and integrated checks.
- `POST /api/library/proposals/{id}/accept` keeps its request and returns `200 {rule_id, sequence}`. `POST /api/library/proposals/retry` takes `{sequence}` for the failed cutoff and returns `204` for an accepted retry, `409` for stale or duplicate attempts. Keep both admin-gated.
- `GET /api/library/scans` adds `proposal_update` only for browser admins. Shared field names (numbers are integers; nullable fields are explicit):

```ts
type Batch = { first: number; through: number; outcome: 'updated' | 'derive_failed' | 'refresh_failed'; messages: string[] }
type ProposalUpdate = {
  requested: number; completed: number; applying_through: number | null
  phase: 'idle' | 'waiting' | 'applying' | 'failed'
  latest: Batch | null; problem: Batch | null
}
```

`first` is the previous completed sequence plus one. `through` is inclusive. `problem` retains the latest failure or warning even when `latest` becomes clean. No per-volume history. Treat a missing field as unavailable, not success.

### Task 1: Atomic acceptance and durable work

**Files** under `crates/taiyaku-library/src/`: create `schema/047_proposal_processing.sql`, `proposal_processing.rs` and `proposal_processing/tests.rs`; modify `schema.rs` (version and migrations), `lib.rs` (export), `proposals.rs` (`accept_with`), `schema/tests.rs`, `proposals/tests.rs`.

**Interfaces:** `proposals::accept_queued(&Connection, i64, &ProposedRule) -> Result<Offer<(i64, i64)>, String>` returns rule ID and sequence. `proposal_processing` exports `Batch` as above, `State { requested: i64, completed: i64, failed_through: Option<i64>, latest: Option<Batch>, problem: Option<Batch> }`, `read(&Connection) -> Result<State, String>`, `finish(&Connection, &Batch) -> Result<(), String>` and `retry(&Connection, i64) -> Result<bool, String>`.

- [ ] Add `proposal_processing_from_46` (upgrade, idle, reopen), `one_decision_many_rows` (`requested == 1` for a grouped accept, unchanged for CLI and refusal), and `queue_write_rolls_back_rule` (aborting SQLite trigger leaves every row open and no new rule).
- [ ] Add `failure_cutoff_survives_restart`: fail 1 with 2 requested, check 2 runnable; fail 2, reopen paused, stale retry false, matching retry true exactly once. Complete 2 with warnings then 3 clean: `completed == 3`, `problem.through == 2`.
- [ ] Run `cargo test -p taiyaku-library --lib proposal` and verify missing queue behavior.
- [ ] Register migration 47. Seed one row at zero with nullable failure and serialized batch fields. Share `accept_with`'s checks and transaction, incrementing only for `accept_queued` after all proposal writes and before commit. No backfill of old decisions.
- [ ] Atomically update latest, problem and success/failure markers. Completion must never consume a newer request. Runnable means `requested > completed` and no failure at the requested cutoff. Retry clears only the current blocking cutoff.
- [ ] Repeat the Rust check including the migration case; expect zero failures. Commit `Record pending library updates with accepted proposals`.

### Task 2: Apply outstanding decisions and publish the result

**Files** under `crates/taiyaku-serve/src/`: create `proposal_apply.rs` and `proposal_apply/tests.rs`; modify `lib.rs` (`FeedMarks`, `serve`), `curation.rs` (accept/retry), `routes.rs` (guarded routes and both posture lists), `scan_feed.rs` (`feed_body`), `curation/tests.rs`, `scan_feed/tests.rs`, `routes/tests.rs`.

**Interfaces:** Consume Task 1's store functions. Add a defaultable `proposal_apply::Coordinator` alongside the two `FeedMarks` counters, `proposal_apply::kick(&Arc<ServeState>)` and `Coordinator::snapshot(&self) -> ProposalUpdate` for the shared contract. Keep the feed memory-only. `curation::retry` mirrors `accept`'s admin guard with a JSON sequence instead of a path ID.

- [ ] In `curation::tests`, use `a_file_backed_library`, `previewed_rule` and a live registry. `accept_applies_with_scans_off` sets `scan_interval_secs = 0`, checks for sequence 1, waits on completion, checks both editions in one served work and a seeded reading position retained. Assert refusal enqueues nothing. Test forbidden retry and absent feed details for non-admins.
- [ ] In `proposal_apply::tests`, use barriers like `match_pass/tests.rs` rather than sleeps: `coalesces_before_cutoff` (two accepts under contention, one pass), `accept_during_apply_and_exit` (next pass, never two workers), `restart_resumes_only_pending` and `changed_rules_stay_changed`. Check paused entries and manual edits.
- [ ] Test `partial_failure_and_retry`, `panic_releases_worker` and `refresh_failure_does_not_complete`: assert invalidation after partial writes, explicit stage and cutoff, no false success, retry once without another rule. Cover warning retention, and a newer decision during failure causing a follow-up pass.
- [ ] Run `cargo test -p taiyaku-serve --lib curation` and `cargo test -p taiyaku-serve --lib proposal_apply`; confirm missing sequence/worker behavior.
- [ ] Wire the routes and shared contract. Kick on successful committed accept/retry from the blocking write path even if the client disconnects. Publish the new requested sequence immediately, including while another job holds the lock. Hydrate the coordinator and kick outstanding work at server startup independently of the scan schedule. Keep startup and ongoing state visible without blocking feed reads.
- [ ] Serialize kicks and exit under one short mutex with a pending-wakeup flag. A single blocking worker reads durable state under the specified locks, captures the cutoff, then applies the live rules; never hold the coordinator mutex over I/O. Merge concurrent requests monotonically. Recheck before going idle, even after a failure.
- [ ] Catch worker panics. Attempt `state.works.refresh_if_moved(&state.library)` after releasing the working connection even after partial writes. Treat `kept` and refused moves as warnings, refresh errors as `refresh_failed`. Persist the result before publishing it, bump `jobs_ended.ended` after refresh and kick the normal fingerprint pass on success. On storage outage surface failure without advancing completion or spinning.
- [ ] Repeat both checks plus `cargo test -p taiyaku-serve --lib scan_feed` and `cargo test -p taiyaku-serve --lib routes`; expect zero failures. Commit `Apply accepted proposals in recoverable background batches`.

### Task 3: Refresh the badge and inbox without losing drafts

**Files** under `web/`: `src/Shell.tsx` (open count), `src/Proposals.tsx` (list), `src/ProposalRow.tsx`, `src/AcceptForm.tsx` (resolution); `tests/Shell.test.tsx`, `tests/Proposals.test.tsx`, `tests/AcceptForm.test.tsx`.

**Interfaces:** Use `useScanFeed()`, `onScanEnd(listener: () => void): () => void` from `src/scanFeed.ts` and `useInboxRefresh()` from `src/shell.ts`. Pass `libraryRevision?: number` (default 0) from Proposals through ProposalRow to AcceptForm.

- [ ] Use `tests/support/scanFeed.ts` to write `refreshes open count without a click` (change only `ended`, weak tab shows different total; stale or failed badge request never wins), `reconciles badge on entry` and `refresh preserves active draft` (focus, filter, typed value survive; disappearing ID closes).
- [ ] Test `old preview cannot unlock changed library`: resolve the old dry run after the revision advances, assert `disabled === true` until the fresh response for the edited candidate arrives. Keep an acknowledged form disabled if the list reload fails.
- [ ] Run `pnpm -C web run test:jsdom Shell Proposals AcceptForm`; confirm stale count and preview failures.
- [ ] Keep an admin feed subscription mounted in Shell. Register and clean up end listeners for count and list, refresh the count on inbox entry, and keep the existing explicit reloads. Reconcile expansion only on the winning response. Preserve the ID-keyed row and candidate; invalidate the preview immediately on revision, retaining debounce and request ordering.
- [ ] Repeat the check and `pnpm -C web run typecheck`; expect zero failures. Commit `Refresh proposal counts and recheck open drafts after library updates`.

### Task 4: Steady comparison and preview

**Files** under `web/`: `src/ProposalRow.tsx` (detail branch), `src/AcceptForm.tsx` (preview and submit), `src/curation.ts` (`consequence`, `THE_FOLD`), `src/styles/admin.css` (proposal detail); `tests/Proposals.browser.test.tsx`, `tests/AcceptForm.browser.test.tsx`, `tests/ProposalRow.test.tsx`, `tests/AcceptForm.test.tsx`, `tests/curation.test.ts`, `tests/styles/admin-proposals.css.test.ts`.

**Interfaces:** Keep `consequence` and `THE_FOLD` exports and Task 3's preview inputs. Render a non-interactive placeholder in the expanded detail slot.

- [ ] Extend `inboxAt` with `holds the comparison steady while loading` at 390 and 1280 CSS pixels. Gate detail, images and resolution separately. For ordinary results assert `Math.abs(after.top - before.top) <= 1` for header across all arrivals, fields across images/preview and Accept across preview. Check the following row moves by at most one text line when ordinary evidence replaces the placeholder. In `panelAt` add `wraps refusal on a phone`: check `scrollWidth <= clientWidth`, no overlap and disabled Accept. Check warning visible before resolution and “Accepting…” during POST.
- [ ] Run `pnpm -C web run test:browser Proposals AcceptForm` and `pnpm -C web run test:jsdom ProposalRow AcceptForm`; observe movement and missing early explanation.
- [ ] Mirror responsive evidence and form geometry while reading, keeping the `4.5rem` thumbnail boxes. Reserve normal preview lines and render the fixed warning before the answer. Use minimum sizes, not clipping; keep errors, refusals and accessible descriptions. Change next-scan wording to automatic application without dropping reader-data consequences.
- [ ] Repeat both checks and `pnpm -C web run test curation admin-proposals`; expect all pass. Commit `Keep proposal comparisons steady while evidence loads`.

### Task 5: Follow accepted decisions across navigation

**Files** under `web/`: create `src/ProposalStatus.tsx`, `tests/ProposalStatus.test.tsx`; modify `src/curation.ts` (`Accepted`, retry), `src/scanFeed.ts` (contract, publish/failure/reset), `src/shell.ts`, `src/Shell.tsx`, `src/Proposals.tsx`, `src/AcceptForm.tsx`, `src/styles/shell.css`, `tests/scanFeed.test.tsx`, `tests/AcceptForm.test.tsx`, `tests/Shell.browser.test.tsx`.

**Interfaces:** Add `sequence: number` to `Accepted`, `retryProposalUpdate(sequence: number): Promise<void>`, `ScanFeed.proposal_update?: ProposalUpdate`, `useScanFeedFailed(): boolean`, and a shell context callback `recordAcceptance(sequence: number, title: string): void`. Shell owns the status across routes. Proposals consumes the problem report and Retry action.

- [ ] Test `active polling follows pending decisions`, `failed poll is not completion` and `completion between polls` with `serveFeed`. Assert active cadence for waiting/applying, immediate ask on accept, unavailable on failed read and recovery. Initial idle success is silent; crossing the local sequence shows completion once.
- [ ] Test `counts decisions not rows`, `warning survives clean result`, `retry does not post accept` and `library progress is separate`. Check title only for the local single decision, count after reload, preserved history with dismissal, and no success from a vanished match job. Include a retry 409 and an accepted response followed by a failed list reload.
- [ ] In a shell browser test navigate inbox → library → reader and back during work. Assert progress survives browsing, stays out of the reader, never overlaps a control at phone width, and clears on loss of admin access.
- [ ] Run `pnpm -C web run test:jsdom scanFeed ProposalStatus AcceptForm` and `pnpm -C web run test:browser Shell`; confirm missing progress behavior.
- [ ] Extend the feed and reset logic, distinguishing live read failure from stopped polling. Forward the accepted sequence and `target.title` before row reload, call `askScanFeed()` on success and retry, and ignore snapshots behind a local decision. Separate the HTTP refusal path from status/read failures.
- [ ] Reserve shell space independent of list geometry. Announce phase changes politely; use `stepLine` for actual library fingerprint/match counts outside the live region. Show a brief success only for observed completion. Distinguish saved-but-partial from failed catalog refresh; expose Retry for the active failed cutoff only. Key local dismissal to the specific historical report.
- [ ] Repeat both checks plus `pnpm -C web run typecheck` and `pnpm -C web run lint`; expect zero failures. Commit `Show proposal processing and recovery in the web shell`.

### Task 6: Verify the complete import flow and publish the guide

**Files:** `docs/guide/libraries.md` (Proposals and Matching editions), `docs/guide/reading.md` (web sidebar), `docs/status.md` (current behavior and measured totals).

**Interfaces:** Exercise the HTTP and feed contract above through the actual web UI. Keep logs and generated archives in session scratch.

- [ ] Use an isolated library with generated paired volumes. Keep the web app open during import. Confirm the badge and list change, accept with scheduling off, navigate away, verify progress and joined editions without another scan. Exercise a queued second acceptance; inspect a narrow comparison under delayed requests.
- [ ] Document the web sequence, separate library matching, retry and CLI distinction. Count Rust tests with `cargo nextest list --workspace --all-features --message-format json` (test cases, excluding filtered binaries); confirm against the gate's JUnit count. Use `pnpm -C web exec vitest run --project node --project jsdom` and `pnpm -C web run test:browser` for web figures.
- [ ] Run `scripts/check-all.sh` with output redirected to a scratch log, preserving exit status. Confirm browser coverage or run `pnpm -C web run test:browser` separately if skipped and available. Check `git diff --check` and the guide against measured behavior. Report the gate's exact final line and any unmeasured checks.
- [ ] Commit `Document automatic proposal processing and import feedback`. Review `git diff origin/main...HEAD` against the spec; resolve findings and rerun affected checks before handoff.
