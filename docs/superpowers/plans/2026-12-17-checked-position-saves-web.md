# Checked position saves, web PR: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Web comic, PDF and EPUB readers send each progress save with a random id and the ids they knew, keep another device's place on 409, and offer to jump there with a dismissible status banner.

**Architecture:** One pure module (`web/src/positionSaves.ts`) generates random save ids, tracks confirmed and unconfirmed own ids per reader session (invalidated on sign-out in `Gate.tsx`), caps `knew` at 64, and classifies 409 answers using the exact rules pinned in `docs/contracts/position-saves.json`. `api.ts` reads every stored position with its `save` id and returns `{ kind: 'conflict', positions }` on 409 instead of throwing. A shared `PositionConflictBanner` component renders the status banner in both `App.tsx` (comic/PDF) and `BookReader.tsx` (EPUB), suppressing saves while open and distinguishing new turns from held keys or scrolls already under way.

**Tech Stack:** TypeScript, React 19, Vitest (`node`, `jsdom`, Playwright `browser`), Biome. No new dependency.

**Spec:** [Checked position saves](../specs/2026-12-16-checked-position-saves-design.md), "The protocol", "Clients", "Web", "Known gaps" and the web lines of "Verification". The server PR merged as `#478`; the iOS PR gets its own plan after sweep PR 1 merges.

## Global Constraints

- `save`: 1 to 64 characters of `A-Z a-z 0-9 _ -`, unique across an account's devices (random). `knew`: ids by edition, at most 64 in all; oldest unconfirmed own ids drop first if over 64. `{}` means nothing known.
- Old server detection: any position without `save` in a `GET` answer shows an old server; leave `knew` out on saves for that session.
- After a failed or empty `GET /progress`, nothing is known: `knew` is `{}`.
- Known ids: opening position plus older ones in the same answer (or only positions on the opened screen when opening elsewhere, such as `landAtEnd` or fallback); an offered position once the offer is drawn; own saves from when they are sent (204 replaces that edition's ids with the confirmed one plus any sent after it). Background reads make nothing known. Lists go at sign-out.
- Finishes (`end` present) send `save` without `knew` on their first send; a retry after a send may have arrived carries the `knew` of its turn. A finish can receive 409 too and follows the refusal table with the `knew` of its turn.
- Banner copy, exact: `"Continue from page 150"` (1-based comic page), `"Continue from 75%"` (rounded book percentage), or `"Finished on another device. Go to the last page"`. Announced with `role="status"` (never `alert`), with a close button (`aria-label="Close"`).
- While the banner is open nothing is sent, including pending debounced saves. Going there sends nothing (for a finish in another edition, opens that edition's last page). Closing it sends the place currently on screen. A turn begun after the banner is drawn closes it and is sent; moving to the next volume closes it and sends its finish. A held key (`event.repeat`) or a scroll already under way does not close it or send.
- A save refused after its reader has closed, unmounted, or moved to the next volume is dropped without a message.
- Closing saves list in-flight own ids in `knew`. (Closing a tab during its first turns in an edition with nothing stored yet stays a documented known gap.)
- Comments say why, never history (`scripts/check-comments.mjs`). Say "directory", never "folder".
- See each new test fail before the code exists. Then apply the defect it names by hand, watch it fail, and restore (`docs/ci.md`, "Hand-mutation, and the two ways it lies").

## Review Focus

1. **Banner suppresses a pending debounced save and held keys / in-flight scrolls:** a turn sitting in the 400 ms / 1000 ms debounce when a 409 arrives is cancelled rather than firing while the banner is open, and an already-held key (`event.repeat`) or coasting scroll does not dismiss the banner or overwrite the server. (Tasks 3 and 4)
2. **Jumping to an offered position or finish sends no save back:** clicking "Continue from ..." or "Go to the last page" moves the reader without triggering `useProgressWrite`, `ComicEndProgress`, or `BookReader`'s `observeMove` / end-save path. (Tasks 3 and 4)
3. **Opening elsewhere (`landAtEnd`, fallback, failed `GET`) does not fabricate knowledge:** opening via previous-volume `landAtEnd` or after a failed `GET /progress` never marks an unshown stored position known, so a turn still surfaces the other device's place. (Tasks 1, 2, 3 and 4)
4. **Refusal after close, volume handoff, or sign-out is silent and harmless:** a 409 settling after unmount, next-volume promotion, or sign-out (`Gate.tsx`) drops silently without updating state, showing a banner, or resending under the next account. (Tasks 1, 3 and 4)
5. **Cross-edition finish and stale/cleared edition `knew` cleanup:** when a 409 carries an unknown finish in another edition (with or without a row for the current edition), accepting jumps to that edition's last page (handling unavailable editions safely), and dismissing sends a save whose `knew` reflects the 409 answer so it does not loop on 409. (Tasks 1, 3 and 4)

---

### Task 1: Client refusal contract and checked-save state machine

**Files:**
- Modify: `docs/contracts/position-saves.json`, `docs/contracts/README.md`, `web/tests/contracts.test.ts`, `web/src/Gate.tsx`, `web/tests/Gate.test.tsx`
- Create: `web/src/positionSaves.ts`, `web/tests/positionSaves.test.ts`

**Interfaces:**
- Produces, in `web/src/positionSaves.ts`:

```ts
export type KnewMap = Record<string, string[]>

export interface KnownPosition {
  edition: string
  save?: string
  finished: boolean
}

export interface RefusalCase {
  answer: ReadonlyArray<{
    edition: string
    save: string
    finished: boolean
    onScreen: boolean
  }>
  save: { edition: string; id: string; knew: KnewMap }
  laterOwn: readonly string[]
  unconfirmedOwn: KnewMap
  openReader: boolean
  isNewest: boolean
}

export type RefusalAction =
  | { kind: 'ignore' }
  | { kind: 'acceptOnScreen'; edition: string; save: string }
  | { kind: 'offer'; edition: string; save: string }
  | { kind: 'resend'; dropEditions: string[] }
  | { kind: 'drop' }

export function classifyRefusal(input: RefusalCase): RefusalAction
export function randomSaveId(): string
export function forgetPositionSaves(): void

export interface PreparedSave {
  readonly id: string
  readonly edition: string
  readonly seq: number
  readonly epoch: number
  readonly turnKnew: KnewMap
  /** Wire fields to attach to the PUT body; `knew` is omitted on first finish send or old server. */
  readonly wire: { save: string; knew?: KnewMap }
}

export type SessionConflict<P extends { edition: string; save?: string }> =
  | { kind: 'ignore' }
  | { kind: 'acceptOnScreen'; position: P }
  | { kind: 'offer'; offered: P; answer: readonly P[] }
  | { kind: 'resend'; isRetry: true }
  | { kind: 'drop' }

export class PositionSaveSession {
  constructor()
  get active(): boolean
  dispose(): void
  seed<P extends { edition: string; save?: string }>(
    positions: readonly P[],
    shown:
      | { kind: 'atIndex'; index: number }
      | { kind: 'onScreenOnly'; isOnScreen: (p: P) => boolean }
      | { kind: 'none' },
  ): void
  beginSave(
    edition: string,
    opts?: { isFinish?: boolean; isRetry?: boolean; reuseId?: string },
  ): PreparedSave
  onSaved(prepared: PreparedSave): void
  onError(prepared: PreparedSave): void
  onConflict<P extends { edition: string; save?: string; end?: unknown }>(
    prepared: PreparedSave,
    answer: readonly P[],
    isOnScreen: (p: P) => boolean,
  ): SessionConflict<P>
  markOfferDrawn<P extends { edition: string; save?: string }>(
    offered: P,
    answer: readonly P[],
    refusedEdition: string,
  ): void
}
```

- [ ] **Step 1: Extend `docs/contracts/position-saves.json` and `docs/contracts/README.md`**
  Add a `"client"` array to `docs/contracts/position-saves.json` with cases covering every row and nuance of "After a refusal" (spec lines 146–160, plus finish 409 using turn's `knew`):
  1. `later own save in this edition` -> `ignore`
  2. `later own save is newest in another edition` -> `ignore`
  3. `other device place in this edition, on screen` -> `acceptOnScreen` (`en`, `w2`)
  4. `other device place in this edition, off screen` -> `offer` (`en`, `w2`)
  5. `other device finish in this edition, off screen` -> `offer` (`en`, `w2`)
  6. `other device finish in this edition, on screen` -> `acceptOnScreen` (`en`, `w2`)
  7. `unknown finish in another edition while this edition is known` -> `offer` (`raw`, `r2`)
  8. `unknown finish in another edition while this edition is also unknown on screen` -> `offer` (`raw`, `r2`)
  9. `older unknown finish in another edition, this edition known` (overtaken, newest) -> `resend` (`dropEditions: []`)
  10. `cleared this edition, open reader` (answer holds another edition `raw: r2`, `knew` named `en: [w1]`) -> `resend` (`dropEditions: ["en"]`)
  11. `cleared this edition, waiting turn` (confirmed `en: [w1]`) -> `drop`
  12. `cleared everywhere, open reader` (`answer: []`, `knew` named `raw: [r1]`) -> `resend` (`dropEditions: ["raw"]`)
  13. `cleared everywhere, waiting turn` (`answer: []`, confirmed `raw: [r1]`) -> `drop`
  14. `gone ids were all unconfirmed own, waiting turn` (`answer: []`, `knew: { en: ["p1"] }`, `unconfirmedOwn: { en: ["p1"] }`, `openReader: false`, `isNewest: true`) -> `resend` (`dropEditions: ["en"]`)
  15. `gone ids mix confirmed and unconfirmed own, waiting turn` (`answer: []`, `knew: { en: ["w1", "p1"] }`, `unconfirmedOwn: { en: ["p1"] }`, `openReader: false`) -> `drop`
  16. `overtaken by newer place in another edition, still newest` (`answer: [raw: r2, en: w1]`, `knew: { en: ["w1"] }`, `isNewest: true`) -> `resend` (`dropEditions: []`)
  17. `overtaken, no longer newest` (`isNewest: false`) -> `drop`
  18. `overtaken by clear while nothing known, still newest` (`answer: []`, `knew: {}`, `isNewest: true`) -> `resend` (`dropEditions: []`)

  Update the `position-saves.json` row in `docs/contracts/README.md` to document the client refusal cases and `web/tests/contracts.test.ts`.

- [ ] **Step 2: Write the failing tests**
  - In `web/tests/contracts.test.ts`: load `position-saves.json`; verify `wire.get`, `wire.put`, `wire.refusedEmpty` shapes and run every case in `client` through `classifyRefusal`, naming `case.name` on failure.
  - In `web/tests/positionSaves.test.ts`:
    - `randomSaveId` returns 1–64 chars matching `/^[A-Za-z0-9_-]+$/`, distinct across 100 calls.
    - `seed` with `atIndex: 0` records index 0 and all older positions; `atIndex` past 0 leaves newer positions unknown; `onScreenOnly` records only matching positions; `none` records `{}`; any position without `save` sets old-server mode (`wire.knew === undefined`).
    - `beginSave` attaches `save` and `knew` including in-flight unconfirmed own saves; 65th id drops oldest unconfirmed own id first while keeping confirmed ids and newest unconfirmed ids; finish first send omits `wire.knew` while retaining `turnKnew`, retry (`isRetry: true`) includes `wire.knew`.
    - `onSaved` replaces confirmed id for that edition and keeps only own saves with `seq > prepared.seq` (a later save still in flight remains listed).
    - `onError` keeps `prepared.id` in unconfirmed own saves so the next save lists it; a subsequent 409 with `[]` recognises it as unconfirmed own and returns `resend`.
    - `onConflict` returning `offer` does **not** add the offered id to `knew` until `markOfferDrawn` is called; once `markOfferDrawn` runs, the offered position and older positions in `answer` are known, and if `refusedEdition` was absent from `answer`, its stale ids are cleared so the next save in `refusedEdition` does not list them.
    - `forgetPositionSaves()` marks existing sessions inactive (`session.active === false`) and makes their late `onConflict`/`onSaved` calls no-op (`ignore`).
  - In `web/tests/Gate.test.tsx`: assert sign-out (and 401 sign-out) invalidates an active `PositionSaveSession`.

- [ ] **Step 3: Run tests to verify they fail**
  Run: `pnpm -C web exec vitest run --project node tests/contracts.test.ts tests/positionSaves.test.ts` and `pnpm -C web exec vitest run --project jsdom tests/Gate.test.tsx`
  Expected: FAIL (`positionSaves` module not found).

- [ ] **Step 4: Implement `web/src/positionSaves.ts` and wire `forgetPositionSaves()` in `web/src/Gate.tsx`**
  - Implement `classifyRefusal` following the spec's 5-row priority order and the unconfirmed-own rule.
  - Implement `randomSaveId` using `crypto.getRandomValues(new Uint8Array(16))` encoded as unpadded base64url (22 chars).
  - Implement `PositionSaveSession` with module-level `accountEpoch` incremented by `forgetPositionSaves()`, and call `forgetPositionSaves()` in `Gate.tsx`'s `ask()` (on account load) and `signOut()`.

- [ ] **Step 5: Run tests, Rust contract check, and hand-mutate**
  Run:
  - `pnpm -C web exec vitest run --project node tests/contracts.test.ts tests/positionSaves.test.ts`
  - `pnpm -C web exec vitest run --project jsdom tests/Gate.test.tsx`
  - `PKG_CONFIG_PATH=/opt/homebrew/opt/libarchive/lib/pkgconfig cargo test -p taiyaku-library --lib saves::`
  - `PKG_CONFIG_PATH=/opt/homebrew/opt/libarchive/lib/pkgconfig cargo test -p taiyaku-serve --lib progress::`
  Expected: PASS on all four.
  Hand-mutate: swap Row 1 and Row 3 in `classifyRefusal`, then drop the unconfirmed-own check, then drop the 64-id eviction — watch the respective test fail each time, then restore.

- [ ] **Step 6: Commit** `Add checked position save contract and state machine`

---

### Task 2: Wire protocol in `api.ts` and `startup.ts`

**Files:**
- Modify: `web/src/api.ts:529-630`, `web/src/startup.ts:30-175`
- Test: `web/tests/api.test.ts`, `web/tests/startup.test.ts`

**Interfaces:**
- Consumes: `KnewMap` from Task 1 (`web/src/positionSaves.ts`).
- Produces, in `web/src/api.ts`:

```ts
export interface ServerPosition extends StoredProgress {
  updated: string
  save?: string
}

export interface PutProgressBody extends StoredProgress {
  save?: string
  knew?: KnewMap
}

export type PutProgressResult =
  | { kind: 'saved' }
  | { kind: 'conflict'; positions: ServerPosition[] }

export async function getProgressPositions(work: string): Promise<ServerPosition[]>
export async function getProgress(work: string): Promise<StoredProgress | undefined>
export function putProgress(
  work: string,
  progress: PutProgressBody,
  opts?: { afterPending?: boolean },
): Promise<PutProgressResult>
```

- Produces, in `web/src/startup.ts`:
  - `StartupPorts.progress?: ...` updated (or `StartupPorts.progressPositions` / `progress` returning `ServerPosition[]` — keep `Opened.progress: StoredProgress | undefined` as `positions[0]` and add `Opened.positions: ServerPosition[]` so existing comic tests stay clean and `App.tsx` gets the full list!).
  - Non-`Unauthenticated` rejection from the progress read degrades to `positions: []`, `progress: undefined` (matching `BookReader.tsx:1576` and spec line 179), while `Unauthenticated` still rejects.

- [ ] **Step 1: Write the failing tests**
  - In `web/tests/api.test.ts`:
    - `getProgressPositions` returns every position newest-first with `edition`, `slot`, `updated`, `end`, `save` intact (including the contract's `wire.get` body); returns `[]` on 204 or empty `positions`; throws on 500 and calls `onUnauthenticated` on 401.
    - `putProgress` sends `save` and `knew` in the JSON body (matching contract `wire.put`), keeps `keepalive: true`, returns `{ kind: 'saved' }` on 204, returns `{ kind: 'conflict', positions }` on 409 (both populated positions and `wire.refusedEmpty` `{"positions":[]}`), throws on 409 with invalid JSON / missing `positions` array, throws on 422/500/401, and preserves `afterPending` / `savesOut` ordering on 409 (settling cleanly so `progressSaved()` resolves).
  - In `web/tests/startup.test.ts`:
    - `openWork` exposes `opened.positions` with all returned positions (and `opened.progress` as the newest).
    - When the progress read rejects with a non-`Unauthenticated` error, `openWork` still opens at slot 0 of the hub with `positions: []` and `progress: undefined` (and no unhandled rejection).
    - When the progress read rejects with `Unauthenticated`, `openWork` still rejects with it.

- [ ] **Step 2: Run tests to verify they fail**
  Run: `pnpm -C web exec vitest run --project node tests/api.test.ts tests/startup.test.ts`
  Expected: FAIL (`getProgressPositions` not exported, `putProgress` throws on 409, `openWork` rejects on progress error).

- [ ] **Step 3: Implement in `web/src/api.ts` and `web/src/startup.ts`**
  - Export `ServerPosition`, `PutProgressBody`, `PutProgressResult`, `getProgressPositions`. Implement `getProgress` in terms of `getProgressPositions` (returning `{ edition, slot, ...(end && { end }) }` from `positions[0]`, or `undefined`).
  - Update `sendProgress` / `putProgress` to return `PutProgressResult`, validating that a 409 body parses as `{ positions: Array }` before returning `{ kind: 'conflict', positions }`.
  - Update `startup.ts` so `StartupPorts.progress` returns `Promise<ServerPosition[]>` (or accepts `StoredProgress | undefined | ServerPosition[]`? Cleaner: update `StartupPorts.progress` to `Promise<ServerPosition[]>` and update `App.tsx:340-343`, `startup.test.ts`, and `App.test.tsx` mocks so there is one unambiguous type!). Catch non-`Unauthenticated` progress read errors to `[]` and return `positions` on `Opened`.

- [ ] **Step 4: Run tests and hand-mutate**
  Run: `pnpm -C web exec vitest run --project node tests/api.test.ts tests/startup.test.ts` and `pnpm -C web typecheck`
  Expected: PASS (update any mock type in `App.test.tsx` if needed so `typecheck` is green).
  Hand-mutate: make `putProgress` throw on 409, then drop `save` from `getProgressPositions` — watch `api.test.ts` fail each time, then restore.

- [ ] **Step 5: Commit** `Carry save ids and 409 conflict answers in progress API`

---

### Task 3: Shared conflict banner and comic/PDF reader integration

**Files:**
- Create: `web/src/PositionConflictBanner.tsx`, `web/tests/PositionConflictBanner.test.tsx`, `web/tests/positionSaves.browser.test.tsx`
- Modify: `web/src/styles/reader.css`, `web/src/App.tsx`, `web/tests/App.test.tsx`

**Interfaces:**
- Consumes: `PositionSaveSession`, `PreparedSave` (Task 1); `getProgressPositions`, `putProgress`, `ServerPosition` (Task 2).
- Produces, in `web/src/PositionConflictBanner.tsx`:

```ts
export type ConflictOfferCopy =
  | { kind: 'comic-page'; page: number }
  | { kind: 'book-percent'; percent: number }
  | { kind: 'finished' }

export interface PositionConflictBannerProps {
  offer: ConflictOfferCopy
  chromeVisible: boolean
  onAccept: () => void
  onDismiss: () => void
  onDrawn?: () => void
}

export function PositionConflictBanner(props: PositionConflictBannerProps): ReactNode
```

- [ ] **Step 1: Write the failing unit & jsdom tests**
  - In `web/tests/PositionConflictBanner.test.tsx`:
    - Renders `role="status"` (not `alert`).
    - Renders exact copy: `"Continue from page 150"`, `"Continue from 75%"`, and `"Finished on another device. Go to the last page"`.
    - Clicking the offer button calls `onAccept`; clicking the close button (`aria-label="Close"`) calls `onDismiss`; `onDrawn` fires once mounted.
  - In `web/tests/App.test.tsx`:
    - Opening seeds `knew` from `positions[0]` and older positions; a turn sends `save` + `knew`; 204 replaces that edition's known id.
    - Opening at `handoff.landAtEnd` knows only a stored position on the last slot; opening after failed/empty `GET /progress` sends `knew: {}`.
    - Old server (`save` absent in `GET` positions) omits `knew` on `PUT`.
    - 409 with another device's place shows `"Continue from page N"`, cancels any pending debounced save, suppresses saves while open; clicking "Continue from page N" jumps without sending a `PUT`; clicking Close sends the place currently on screen with the offered id now in `knew`.
    - 409 with an unknown finish in another edition shows `"Finished on another device. Go to the last page"`; clicking it opens that edition's last page without sending a `PUT` (and does not trigger `ComicEndProgress` to re-save).
    - 409 with another device's place already on screen (including either slot of a two-page spread) shows no banner and records its id as known.
    - 409 after a mark-as-unread clear (`{"positions":[]}`) resends automatically without the gone ids (capped against loops).
    - New turn (`!event.repeat`) after banner is drawn closes banner and sends; held key (`event.repeat: true`) does NOT close banner and sends nothing.
    - Moving to the next volume while banner is open closes banner and sends the finish (`save` without `knew` on first attempt).
    - 409 returning after unmount / volume handoff is dropped silently.
    - Closing flush (`pagehide` / `visibilitychange`) after an unanswered save includes the unanswered save's id in `knew`.

- [ ] **Step 2: Run tests to verify they fail**
  Run: `pnpm -C web exec vitest run --project jsdom tests/PositionConflictBanner.test.tsx tests/App.test.tsx`
  Expected: FAIL.

- [ ] **Step 3: Implement `PositionConflictBanner.tsx`, CSS in `reader.css`, and wire `App.tsx`**
  - Style `.position-conflict-banner` using existing Ink tokens (`--reader-panel`, `--reader-hair`, `--text`, `--accent`, safe-area padding, top clearance below chrome bar when visible, `z-index` below modals/handoff dialogs and above page canvas).
  - In `App.tsx`:
    - Create a `PositionSaveSession` per opened work (disposed on work change, unmount, or volume promotion).
    - Seed in `openWork` completion based on whether `restore` landed at `positions[0]` (including `carriedEdition` with valid `positions[0]`) vs `landAtEnd`/fallback (`onScreenOnly`).
    - Route all `App.tsx` saves (`writeProgress`, `ComicEndProgress`, `confirmVolume`, banner dismiss) through a single `sendCheckedProgress(work, position, opts)` helper that:
      - Blocks sends while a conflict banner is open (except explicit dismiss or next-volume finish).
      - Calls `session.beginSave(position.edition, { isFinish: position.end !== undefined, isRetry })`, calls `putProgress`, and on settle checks `session.active && mounted` before handling `saved` / `conflict` / error.
      - On `offer`: cancels `writeProgress`, sets `conflictBanner` state (computing 1-based page from `allSlots(resolver, edition)[slot]?.page + 1`, or `'finished'` if `offered.end !== undefined`).
      - On `resend`: immediately resends with `isRetry: true` (max 2 automatic resends per turn).
    - Add a `skipNextProgressWrite` ref for accepting an offer so jumping to the offered slot/edition never triggers `useProgressWrite`, and seed `finishedEdition.current = offered.edition` when accepting a finish.
    - Track scroll-in-progress (`scroll` + `scrollend` / 150 ms quiet timer on `pageAreaRef`) so a scroll already under way when the banner draws does not dismiss it, while a fresh non-repeat turn or fresh scroll after settling closes the banner and saves. In scroll mode (where `session.state.slot` does not move on ordinary scroll), compute `isOnScreen` and the dismissed on-screen position from the currently visible viewport slot rather than a stale `state.slot`.
    - On `confirmVolume`, clear `conflictBanner` and mark the outgoing session disposed on `commitOutgoing` (after queuing the closing flush & completion finish).

- [ ] **Step 4: Write and run Playwright browser tests in `web/tests/positionSaves.browser.test.tsx`**
  Cover real layout and browser interaction for the comic reader:
  - Banner renders visibly above the page without blocking navigation; "Continue from page N" moves to that page with 0 PUTs; Close sends the current page with updated `knew`.
  - Held key (`repeat: true`) keeps the banner open and sends nothing; releasing and pressing a fresh key (`repeat: false`) closes the banner and sends.
  - Scroll already under way in scroll mode does not dismiss the banner; a fresh scroll after settling does.
  - Closing save (`pagehide` / `visibilitychange`) after an unanswered save includes the unanswered save's id in `knew`.

- [ ] **Step 5: Run tests and hand-mutate**
  Run:
  - `pnpm -C web exec vitest run --project jsdom tests/PositionConflictBanner.test.tsx tests/App.test.tsx`
  - `pnpm -C web exec vitest run --project browser tests/positionSaves.browser.test.tsx`
  Expected: PASS.
  Hand-mutate: drop `writeProgress.cancel()` on 409 offer, drop `!event.repeat` check, drop `skipNextProgressWrite` on accept — watch the corresponding test fail each time, then restore.

- [ ] **Step 6: Commit** `Show conflict banner and send checked saves in comic reader`

---

### Task 4: Book reader (`BookReader.tsx`) integration

**Files:**
- Modify: `web/src/BookReader.tsx`, `web/tests/BookReader.test.tsx`, `web/tests/positionSaves.browser.test.tsx`

**Interfaces:**
- Consumes: `PositionSaveSession` (Task 1); `getProgressPositions`, `putProgress`, `ServerPosition` (Task 2); `PositionConflictBanner` (Task 3).

- [ ] **Step 1: Write the failing jsdom and browser tests**
  - In `web/tests/BookReader.test.tsx`:
    - Opening fetches `getProgressPositions(work)` (degrading to `[]` / `knew: {}` on non-`Unauthenticated` error); resumed open seeds `positions[0]` and older; `endsOnOpening` seeds only positions on the last block; old server omits `knew`.
    - Page turn sends `save` + `knew`; reaching book end sends `save` without `knew` on first attempt, and retry after 409 overtaken sends `knew`.
    - 409 with another device's book position shows `"Continue from 75%"` (computed via `Math.round(through(edition, slot) * 100)`), cancels pending observation & `save` debounce, and suppresses saves while open.
    - Clicking `"Continue from 75%"` jumps to that block without sending a `PUT` (does not trigger `observeMove` -> `save`).
    - 409 with an unknown finish in another book edition shows `"Finished on another device. Go to the last page"`; clicking it opens that edition's last block without sending a `PUT` (seeding `restoreEnd` so it does not re-save).
    - Clicking Close sends the current on-screen position with updated `knew`.
    - Held key (`event.repeat: true`) does not dismiss the banner or send; fresh turn (`!event.repeat`) closes the banner and sends.
    - Moving to next volume closes banner and sends outgoing completion finish; 409 after unmount/handoff is dropped silently.
    - Closing flush (`pagehide` / `visibilitychange`) after an unanswered save includes its id in `knew`.
  - In `web/tests/positionSaves.browser.test.tsx`:
    - Add book-reader Playwright cases: `"Continue from N%"` jump with 0 PUTs, finish in another edition opening its last page with 0 PUTs, scroll/slide already under way not dismissing the banner vs fresh scroll/turn after settling dismissing and saving, and closing save after an unanswered save.

- [ ] **Step 2: Run tests to verify they fail**
  Run:
  - `pnpm -C web exec vitest run --project jsdom tests/BookReader.test.tsx`
  - `pnpm -C web exec vitest run --project browser tests/positionSaves.browser.test.tsx`
  Expected: FAIL.

- [ ] **Step 3: Implement in `web/src/BookReader.tsx`**
  - Switch initial load from `getProgress(work)` to `getProgressPositions(work)` (re-throwing `Unauthenticated`, catching other errors to `[]`).
  - Create a `PositionSaveSession` per opened book (disposed on work change, unmount, or outgoing handoff commit); seed `atIndex: 0` when `resumed && !endsOnOpening`, `onScreenOnly` when `endsOnOpening` or fallback, `none` on empty/failed read.
  - Route debounced `save`, `confirmVolume` completion, and banner dismiss through one `sendCheckedBookProgress(position, opts)` helper mirroring `App.tsx`:
    - On 409 `acceptOnScreen`: check `p.edition === place.edition && (p.slot === currentSlot || (host && shows(host, p.slot)))`.
    - On 409 `offer`: `cancelObservation(); save.cancel();`, open `PositionConflictBanner` (`book-percent` via `Math.round(through(targetEdition, offered.slot) * 100)`, or `finished` if `offered.end !== undefined`), call `session.markOfferDrawn` via `onDrawn`.
    - On accept: clear banner, `cancelObservation(); save.cancel()`, set `savedPosition.current` (and `restoreEnd.current` when finish), navigate to offered block/edition via `setPlace` without calling `savePlacing` / `observeMove` (so 0 PUTs are sent).
    - On dismiss: clear banner, send current on-screen `{ edition, slot: Math.min(resumeBlock(host), lastBlock), ...(end && { end }) }`.
    - Suppress saves in `observe` while banner is open; track active scroll/slide (`sliding` / `scroll` + `scrollend` / 150 ms quiet window) and `!event.repeat` so only a turn or scroll *begun after* the banner is drawn closes it and saves.
    - Note: cancelling a pending `save` debounce in `beginReadingMove` or layout effects must never clear `PositionSaveSession`'s in-flight own save ids.

- [ ] **Step 4: Run tests and hand-mutate**
  Run:
  - `pnpm -C web exec vitest run --project jsdom tests/BookReader.test.tsx`
  - `pnpm -C web exec vitest run --project browser tests/positionSaves.browser.test.tsx`
  Expected: PASS.
  Hand-mutate: drop `save.cancel()` on 409 offer, drop `restoreEnd` seeding on finish accept, drop scroll-already-under-way guard — watch the corresponding test fail each time, then restore.

- [ ] **Step 5: Commit** `Show conflict banner and send checked saves in book reader`

---

### Task 5: Real library check, docs, notes, and full gate

**Files:**
- Modify: `docs/guide/reading.md`, `docs/notes.md`, `docs/status.md` (web test counts only; known gaps go in with the iOS PR per spec)

- [ ] **Step 1: Verify against a real library (two browser tabs)**
  Build the web app (`pnpm -C web build`, ensuring wasm binding is built) and run `taiyaku serve --web web/dist` against a copy of a real library (scans off; original library untouched). Open two browser tabs signed into the same account on a comic, a book, and a multi-edition volume:
  - Tab A turns a page -> 204 with `save` + `knew`.
  - Tab B (which opened before Tab A's turn) turns a page -> 409, shows `"Continue from page N"` / `"Continue from N%"`, Tab A's place stays on server.
  - Test "Continue" (0 PUTs), Close (sends Tab B's page -> 204), new turn after banner (closes & saves), held key (keeps banner), finish in another edition (`"Finished on another device. Go to the last page"`), and Mark as unread from Library while a reader is open (next turn resends cleanly).
  Record what was checked and what was not.

- [ ] **Step 2: Update `docs/guide/reading.md` and `docs/notes.md`**
  - `docs/guide/reading.md`: add a short paragraph describing the multi-device resume banner when another device or tab saved a newer place or finished the volume, how going there / closing / turning a page behaves, and that a finish in another edition opens that edition's last page.
  - `docs/notes.md`: add a concise section for the web PR covering the client refusal contract, what was verified in Playwright and on the real-library copy, and what was not (e.g. closing-tab first-turns gap, iOS). Cite the spec; repeat none of it.

- [ ] **Step 3: Run the full verification suite and recount web tests**
  Run (logging long outputs to `/Users/davey/.local/state/agents/taiyaku/position-save-check/scratch/`, never through `tail`):
  - `pnpm -C web install --frozen-lockfile --lockfile-only`
  - `pnpm -C web typecheck`
  - `pnpm -C web lint`
  - `pnpm -C web test:coverage`
  - `pnpm -C web test:browser`
  - `pnpm -C web build`
  - `node scripts/check-comments.mjs`
  - `git diff --check`
  - `PKG_CONFIG_PATH=/opt/homebrew/opt/libarchive/lib/pkgconfig cargo test -p taiyaku-library --lib saves::`
  - `PKG_CONFIG_PATH=/opt/homebrew/opt/libarchive/lib/pkgconfig cargo test -p taiyaku-serve --lib progress::`
  Update the web test counts in `docs/status.md` (`node`, `jsdom`, and `browser` lines) to match the fresh run.

- [ ] **Step 4: Commit** `Document web checked position saves and update test counts`

- [ ] **Step 5: Full branch review**
  Have a fresh reviewer inspect `origin/main...HEAD`, fix every finding, re-verify, and report the findings to davey before opening the PR.
