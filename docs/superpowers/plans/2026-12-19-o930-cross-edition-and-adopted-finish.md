# O930: Cross-Edition Opening Check and iOS Adopted-Finish Notice Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close `O930` by refusing checked position saves that do not know the volume's newest position in any edition (Rust server, shared contract, web, iOS), surfacing `"Finished on another device. Go to the last page"` on iOS when opening a newly adopted finish while keeping already-finished rereads banner-free, and recording Decision 4 and same-screen waiting-turn handling as settled by-design.

**Architecture:** Extend `taiyaku_library::saves::judge` and both clients' `classifyRefusal` from "unknown newest *finish* in another edition" to "unknown newest position in another edition", backed by updated vectors in `docs/contracts/position-saves.json`. Add edition-labelled cross-edition non-finish banner copy and cross-media navigation on web and iOS, fix `BookReader.tsx`'s `carriedEdition` seed, and add `priorWasFinished` + non-persisted `adoptedFinishPosition`/`adoptedFinishOffer` handling in iOS `prepareTaiyakuReader` and `ReaderProgressSession`.

**Tech Stack:** Rust (`taiyaku-library`, `taiyaku-serve`), JSON shared contract (`docs/contracts/position-saves.json`), TypeScript / React / Vitest (node, jsdom, Playwright browser), Swift / UIKit / SwiftUI / SwiftPM / XCTest & Swift Testing (`TaiyakuKit`).

**Spec:** [docs/superpowers/specs/2026-12-19-o930-cross-edition-and-adopted-finish-design.md](../specs/2026-12-19-o930-cross-edition-and-adopted-finish-design.md)

## Global Constraints

- Zero SQLite schema migrations on server or iOS; no new wire fields on `PUT /api/works/{work}/progress`.
- Preserve Decision 4: `saves::judge_unlisted` stays unchanged (first-send finishes omit `knew` and still beat newer in-progress places while remaining blocked by unknown `O928` clears).
- Preserve same-screen waiting-turn handling in `ReaderPositionGate` / `ReaderProgressSession` and existing `recordOfferDrawn` (iOS) / `markOfferDrawn` (web) scoping.
- Exact banner copy:
  - Same-edition comic: `"Continue from page N"`
  - Same-edition book: `"Continue from P%"`
  - Cross-edition same-media (and cross-media on iOS): `"Continue from page N (<label>)"` / `"Continue from P% (<label>)"` (falling back to edition key when label is blank)
  - Cross-media non-finish on web: `"Continue in <label>"`
  - Any finish offer: `"Finished on another device. Go to the last page"`
- Say "directory", never "folder", in any new UI text, docs, or code; pass `node scripts/check-comments.mjs` (no history markers in added comments).
- Hand-mutate key new assertions before trusting them (see `docs/ci.md`).

## Review Focus

- **Narrowed account hiding a newer edition:** `put_checked_progress` must judge only against `sent_in`, so a hidden edition's newer position never causes an unresolvable `409` on a visible edition (pinned in Task 1).
- **Empty or whitespace-only edition label on a cross-edition offer:** Both web (`PositionConflictBanner` / `App` / `BookReader`) and iOS (`ServerPositionOffer` / `AppRouter`) must fall back to the edition key and never emit empty parentheses `"()"` (pinned in Tasks 2 and 3).
- **Web cross-edition non-finish acceptance without spurious `PUT` and cross-media navigation:** Comic `App.tsx` switches `authority` and `viewing` with `skipNextProgressWrite` (0 `PUT`s), and `BookReader.tsx` navigates to `/read/<work>` on a non-finish comic offer (pinned in Task 2).
- **iOS adopted-finish dismiss vs. early scroll vs. subsequent turn:** Tapping `×` on an unmoved open sends `0 PUTs` and keeps the volume finished; a later turn sends `PUT` carrying the finish `saveID` in `knew` (`204`); a scroll started before `offeredAt` does not dismiss the pill or erase the finish (pinned in Task 4).
- **Waiting local turn takes precedence over `priorWasFinished` suppression:** If a `needsSync = 1` waiting turn exists when `priorServerReadState == .finished`, `pendingOffersByEdition` still fires first rather than letting `priorWasFinished` silently settle over a conflicting waiting turn (pinned in Task 4).

---

### Task 1: Update shared contract and Rust server `saves::judge`

**Files:**
- Modify: `docs/contracts/position-saves.json`
- Modify: `crates/taiyaku-library/src/saves.rs:147-185`
- Test: `crates/taiyaku-library/src/saves/tests.rs`
- Test: `crates/taiyaku-serve/src/routes/tests.rs`

**Interfaces:**
- Produces:
  - Updated `docs/contracts/position-saves.json` (`server` and `client` vectors) consumed verbatim by Tasks 2 and 3.
  - `taiyaku_library::saves::judge(...) -> Verdict` refusing whenever `positions.first()` is unknown to `knew` (regardless of `end`).

- [ ] **Step 1: Update `docs/contracts/position-saves.json` with O930 server and client vectors**

  In `server`:
  - Change `"a newer place in another edition"` (`stored: [raw/r2, en/w1]`, `knew: { en: [w1], raw: [r1] }`) verdict from `"write"` to `"refuse"`.
  - Add `"a known newer place in another edition"` (`stored: [raw/r2, en/w1]`, `overtaken: false`, `put: { edition: "en", save: "p2", knew: { en: ["w1"], raw: ["r2"] } }` → `"write"`).
  - Add `"an older unknown place in another edition"` (`stored: [en/w1, raw/r2]`, `overtaken: false`, `put: { edition: "en", save: "p2", knew: { en: ["w1"] } }` → `"write"`).
  - Add `"first save in an edition over unknown place in another edition"` (`stored: [raw/r1]`, `overtaken: false`, `put: { edition: "en", save: "p2", knew: {} }` → `"refuse"`).

  In `client`:
  - Update `"cleared this edition, open reader"` (`answer: [raw/r2]`, `knew: { en: [w1] }`, `openReader: true`) → `{"kind":"offer","edition":"raw","save":"r2"}`; add `"cleared this edition with known other edition, open reader"` (`knew: { en: ["w1"], raw: ["r2"] }`) → `{"kind":"resend","dropEditions":["en"]}`.
  - Update `"cleared this edition, waiting turn"` (`answer: [raw/r2]`, `knew: { en: [w1] }`, `openReader: false`) → `{"kind":"offer","edition":"raw","save":"r2"}`; add `"cleared this edition with known other edition, waiting turn"` (`knew: { en: ["w1"], raw: ["r2"] }`) → `{"kind":"drop"}`.
  - Update `"overtaken by newer place in another edition, still newest"` and `"overtaken, no longer newest"` (`answer: [raw/r2, en/w1]`, `knew: { en: [w1] }`) → `{"kind":"offer","edition":"raw","save":"r2"}`; add `"overtaken while newest in another edition is known, still newest"` (`knew: { en: ["w1"], raw: ["r2"] }`, `isNewest: true`) → `{"kind":"resend","dropEditions":[]}` and `"overtaken while newest in another edition is known, no longer newest"` (`isNewest: false`) → `{"kind":"drop"}`.
  - Update `"unknown clear with other-edition non-finish, open reader"` (`answer: [raw/r2]`, `cleared: "c1"`, `knew: {}`, `knewClear: null`, `openReader: true`) → `{"kind":"offer","edition":"raw","save":"r2"}`.
  - Add `"unknown non-finish in another edition while this edition is known"` (`answer: [raw/r2, en/w1]`, `knew: { en: ["w1"] }`) → `{"kind":"offer","edition":"raw","save":"r2"}`.
  - Add `"unknown non-finish in another edition while this edition is also unknown on screen"` (`answer: [raw/r2, en/w2 (onScreen: true)]`, `knew: { en: ["w1"] }`) → `{"kind":"offer","edition":"raw","save":"r2"}`.
  - Add `"older unknown non-finish in another edition, this edition known"` (`answer: [en/w1, raw/r2]`, `knew: { en: ["w1"] }`) → `{"kind":"resend","dropEditions":[]}`.

- [ ] **Step 2: Run Rust contract tests to verify failure**

  Run: `cargo test -p taiyaku-library saves::tests`
  Expected: FAIL on `"a newer place in another edition"` and `"first save in an edition over unknown place in another edition"` (returns `Write` instead of `Refuse`).

- [ ] **Step 3: Update `saves::judge` in `crates/taiyaku-library/src/saves.rs`**

  In `saves::judge` (`crates/taiyaku-library/src/saves.rs:166-180`):
  - Replace `(_, Some(newest)) if newest.end.is_some() && !known(newest) => Verdict::Refuse,` with `(_, Some(newest)) if !known(newest) => Verdict::Refuse,`.
  - Remove the now-subsumed `(_, Some(newest)) if overtaken && !known(newest) => Verdict::Refuse,` arm (keep `(_, None) if overtaken || !knew.is_empty() => Verdict::Refuse,`).
  - Leave `saves::judge_unlisted` unchanged.

- [ ] **Step 4: Add route-level tests in `crates/taiyaku-serve/src/routes/tests.rs`**

  Add tests asserting:
  1. `put_progress_refuses_unknown_newer_non_finish_in_another_edition_and_accepts_once_known`: `PUT` to `raw` creates `r2` (non-finish); `PUT` to `en` with `knew: { en: [w1] }` returns `409` with `[raw/r2, en/w1]`; retrying `en` with `knew: { en: [w1], raw: [r2] }` returns `204` and makes `en` newest.
  2. `put_progress_accepts_save_when_hidden_edition_is_newer_for_narrowed_grant` (Review Focus #1): a work with two editions in two libraries; edition B has a newer non-finish position, then the reader's grant is narrowed to only edition A's library; `PUT` to edition A knowing only edition A's save returns `204` (never refused over the hidden edition).
  3. Confirm existing first-send finish (no `knew`) over a newer non-finish place in another edition still returns `204` (Decision 4).

- [ ] **Step 5: Run Rust tests and hand-mutate**

  Run: `cargo test -p taiyaku-library saves && cargo test -p taiyaku-serve put_progress`
  Temporarily restore `newest.end.is_some() &&` in `saves::judge`, verify `saves::tests` and `put_progress_refuses_unknown_newer_non_finish_in_another_edition_and_accepts_once_known` fail, then revert the mutation and re-run until green.

- [ ] **Step 6: Commit**

  ```bash
  git add docs/contracts/position-saves.json crates/taiyaku-library/src/saves.rs crates/taiyaku-library/src/saves/tests.rs crates/taiyaku-serve/src/routes/tests.rs
  git commit -m "Refuse checked saves over unknown newer places in another edition"
  ```

---

### Task 2: Web cross-edition offers, banner copy, cross-media navigation, and `BookReader` handoff seed

**Files:**
- Modify: `web/src/positionSaves.ts:125-150`
- Modify: `web/src/PositionConflictBanner.tsx:1-30`
- Modify: `web/src/App.tsx:2484-2525`
- Modify: `web/src/BookReader.tsx:1745-1765,1945-1985,3565-3585`
- Test: `web/tests/positionSaves.test.ts`
- Test: `web/tests/PositionConflictBanner.test.tsx`
- Test: `web/tests/App.test.tsx`
- Test: `web/tests/BookReader.test.tsx`
- Test: `web/tests/positionSaves.browser.test.tsx`

**Interfaces:**
- Consumes: `docs/contracts/position-saves.json` from Task 1.
- Produces:
  - `ConflictOfferCopy` union in `web/src/PositionConflictBanner.tsx`:
    - `{ kind: 'comic-page'; page: number; editionLabel?: string }`
    - `{ kind: 'book-percent'; percent: number; editionLabel?: string }`
    - `{ kind: 'other-edition'; editionLabel: string }`
    - `{ kind: 'finished' }`
  - `classifyRefusal` in `web/src/positionSaves.ts` matching all `client` vectors in `docs/contracts/position-saves.json`.

- [ ] **Step 1: Run `web/tests/positionSaves.test.ts` to confirm red against Task 1's contract**

  Run: `pnpm -C web test -- tests/positionSaves.test.ts`
  Expected: FAIL on the updated/new cross-edition non-finish client contract vectors.

- [ ] **Step 2: Update `classifyRefusal` in `web/src/positionSaves.ts`**

  Replace `newestUnknownFinishOther` with `newestUnknownOther = newest !== undefined && newest.edition !== save.edition && !isKnown(newest.edition, newest.save)`, and use `!newestUnknownOther` in Row 3 and `newestUnknownOther` in Row 4.

- [ ] **Step 3: Write failing tests for banner copy, cross-edition/cross-media offers, and `BookReader` `carriedEdition` seed**

  - `web/tests/PositionConflictBanner.test.tsx`:
    - `comic-page` with `editionLabel: "Japanese"` renders `"Continue from page 90 (Japanese)"`; without `editionLabel` (or blank/whitespace) renders `"Continue from page 90"`.
    - `book-percent` with `editionLabel: "Japanese"` renders `"Continue from 75% (Japanese)"`; without `editionLabel` renders `"Continue from 75%"`.
    - `other-edition` with `editionLabel: "EPUB"` renders `"Continue in EPUB"`.
    - `finished` stays `"Finished on another device. Go to the last page"`.
  - `web/tests/App.test.tsx`:
    - Comic reading `en` receives `409` with newer non-finish comic `raw` (`label: "Japanese"`): shows `"Continue from page N (Japanese)"`; clicking it switches `authority` and `viewing` to `raw` at that slot with `0` extra `PUT`s (Review Focus #3); dismissing sends `en` carrying `raw`'s save id in `knew`.
    - Comic reading `en` receives `409` with newer non-finish comic `raw` whose `label` is `""` / whitespace: falls back to `"Continue from page N (raw)"` (Review Focus #2).
    - Comic reading `en` receives `409` with newer non-finish book edition `epub` (`book: true, label: "Novel"`): shows `"Continue in Novel"` and clicking navigates to `/book/<work>`.
  - `web/tests/BookReader.test.tsx`:
    - Book reading `en` receives `409` with newer non-finish book `raw` (`label: "Japanese"`): shows `"Continue from P% (Japanese)"`; clicking jumps to `raw` at that block; dismissing sends `en` carrying `raw`'s save id in `knew`.
    - Book reading `en` receives `409` with newer non-finish comic edition `comic` (`book: false, label: "Manga"`): shows `"Continue in Manga"` and clicking navigates to `/read/<work>` (Review Focus #3).
    - Book opened with `carriedEdition: "en"` when `positions[0]` is non-finish `raw/r2` (resumed via `counterpart`): first turn in `en` sends `knew` containing `raw: ["r2"]` and gets `204` with no banner.
  - `web/tests/positionSaves.browser.test.tsx`:
    - End-to-end Playwright browser case: comic reader in `en` hits `409` with newer non-finish `raw` → banner displays `"Continue from page … (<label>)"` → clicking switches to `raw` at that page with `0` additional `PUT`s.

- [ ] **Step 4: Run failing web tests**

  Run: `pnpm -C web run test:coverage -- tests/PositionConflictBanner.test.tsx tests/App.test.tsx tests/BookReader.test.tsx`
  Expected: FAIL on the new tests.

- [ ] **Step 5: Implement changes in `PositionConflictBanner.tsx`, `App.tsx`, and `BookReader.tsx`**

  - `web/src/PositionConflictBanner.tsx`: update `ConflictOfferCopy` and `offerCopy` (trimming `editionLabel`; omit parenthetical when `editionLabel` is absent/empty).
  - `web/src/App.tsx`: resolve non-empty trimmed edition label from `detailRef.current?.editions` (falling back to `offered.edition`); build `{ kind: 'other-edition', editionLabel }` when `offered.edition` is a book edition (`detailEdition?.book === true || !current.editions.includes(offered.edition)`); otherwise `{ kind: 'comic-page', page, ...(offered.edition !== current.state.authority ? { editionLabel } : {}) }`.
  - `web/src/BookReader.tsx`:
    - Resolve non-empty trimmed edition label from `book.editions[offered.edition]` / `detailRef.current?.editions` (falling back to `offered.edition`).
    - Build `{ kind: 'other-edition', editionLabel }` when `!Object.hasOwn(book.editions, offered.edition)`; otherwise `{ kind: 'book-percent', percent, ...(offered.edition !== place.edition ? { editionLabel } : {}) }`.
    - In `acceptConflictOffer`, remove `offered.end !== undefined &&` from the cross-media comic navigation check (`isComicOffer = offered.end?.kind === 'comic' || (detailEdition !== undefined && detailEdition.book !== true)`).
    - Update `landedAtStored` to `!endsOnOpening && resumed && (!sameEdition || opening.block === saved.slot)`.

- [ ] **Step 6: Verify web node, jsdom, browser tests, typecheck, and hand-mutate**

  Run:
  - `pnpm -C web test -- tests/positionSaves.test.ts`
  - `pnpm -C web run test:coverage -- tests/PositionConflictBanner.test.tsx tests/App.test.tsx tests/BookReader.test.tsx`
  - `pnpm -C web exec vitest run --project browser tests/positionSaves.browser.test.tsx`
  - `pnpm -C web run typecheck`
  Hand-mutate `landedAtStored` in `BookReader.tsx` and the cross-media navigation guard, confirm the new tests fail, then restore and re-run until green.

- [ ] **Step 7: Commit**

  ```bash
  git add web/src/positionSaves.ts web/src/PositionConflictBanner.tsx web/src/App.tsx web/src/BookReader.tsx web/tests/
  git commit -m "Handle cross-edition non-finish offers and book handoff seeding on web"
  ```

---

### Task 3: iOS cross-edition newest-position check, offer copy, and `ProgressServerStub`

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/CoreModels/PositionSaves.swift:178-220`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/ReaderEngine/ServerPositionOffer.swift:5-40`
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift:6255-6280,8130-8145,8305-8320,10115-10135`
- Modify: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/ProgressSyncTests.swift:404-420` (`ProgressServerStub`)
- Test: `clients/ios/Packages/TaiyakuKit/Tests/TaiyakuAPITests/PositionSaveContractTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/ProgressServerStubContractTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/CrossEditionOfferTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/CheckedPositionSaveProbeTests.swift`
- Test: `clients/ios/Packages/TaiyakuKit/Tests/ReaderOnScreenTests/ServerPositionOfferLayoutTests.swift`

**Interfaces:**
- Consumes: `docs/contracts/position-saves.json` from Task 1.
- Produces:
  - `PositionSaveCheck.classifyRefusal(_:)` matching all `client` vectors in `docs/contracts/position-saves.json`.
  - `ServerPositionOffer.init(position:editionLabel:onAccept:onDismiss:onDrawn:)` (default `editionLabel: String? = nil`) formatting `"Continue from page N (<label>)"` / `"Continue from P% (<label>)"` when `editionLabel` is non-empty trimmed and `!position.isCompleted`.
  - `ProgressServerStub` matching all `server` vectors in `docs/contracts/position-saves.json`.

- [ ] **Step 1: Run SwiftPM contract tests to confirm red against Task 1's contract**

  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "PositionSaveContractTests|ProgressServerStubContractTests"`
  Expected: FAIL on the updated/new cross-edition non-finish vectors in both `PositionSaveContractTests` and `ProgressServerStubContractTests`.

- [ ] **Step 2: Update `PositionSaves.swift` and `ProgressServerStub`**

  - `CoreModels/PositionSaves.swift`: replace `newestUnknownFinishOther` with `newestUnknownOther = newest.map { $0.edition != input.save.edition && !isKnown(edition: $0.edition, id: $0.save) } ?? false`, using `!newestUnknownOther` in Row 3 and `newestUnknownOther` in Row 4.
  - `Tests/AppUITests/ProgressSyncTests.swift` (`ProgressServerStub`): remove `newest.position.isCompleted,` from Row 4 (lines 405–413).

- [ ] **Step 3: Write failing iOS tests for cross-edition non-finish offers and banner copy**

  In `CrossEditionOfferTests.swift`:
  - `testPrepareTaiyakuReaderOffersUnknownNewerNonFinishInOtherEdition`: offline waiting turn in `en` vs. newer non-finish in `raw` creates `pendingOffersByEdition["en"]` targeting `raw` without adopting `raw` over the waiting offer; `resolvedEditionKey` stays `"en"`.
  - `testReadServerPositionOffersUnknownNewerNonFinishInOtherEdition`: returning from background / edition switch on `en` when `raw` has a newer unknown non-finish returns `.conflicting` + `PendingPositionOffer` targeting `raw`.
  - `testLiveRefusalCrossEditionNonFinishAcceptAndDismiss`: live turn in `en` gets `409` with newer non-finish `raw` → offers `raw` → accepting switches to `raw` at that page with `0` extra `PUT`s (both comic→comic and comic↔EPUB via `ReconciledOfferDestination.resolve`); dismissing sends `en` with `raw`'s save id in `knew` (`204`).
  - `testServerPositionOfferTitleIncludesEditionLabelOnlyWhenCrossEditionNonFinish`: verifies `"Continue from page 90 (Japanese)"`, `"Continue from 75% (Japanese)"`, whitespace/empty label fallback to `"raw"` (Review Focus #2), same-edition unchanged (`"Continue from page 90"`), and finish unchanged (`"Finished on another device. Go to the last page"`).

- [ ] **Step 4: Run failing tests**

  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter CrossEditionOfferTests`
  Expected: FAIL on the new tests.

- [ ] **Step 5: Implement iOS cross-edition checks and offer label**

  - `ReaderEngine/ServerPositionOffer.swift`: add `editionLabel: String? = nil` parameter to `init` and `title(for:editionLabel:)`; trim `editionLabel` and append `" (\(trimmed))"` only when `!position.isCompleted` and `!trimmed.isEmpty`.
  - `AppUI/AppRouter.swift`:
    - `prepareTaiyakuReader`: drop `&& newest.end != nil` in `newestUnknownOther` (line 8136); change adoption-skip guard (line 8312) from `&& $0.offeredPosition.isCompleted` to `&& $0.offeredPosition.editionKey != $0.refusedEditionKey`.
    - `readServerPosition`: drop `newest.end != nil,` (line 6261).
    - `serverPositionOffer`: when `!position.isCompleted && position.editionKey != currentActiveEditionKey`, resolve the target edition's non-empty trimmed label from `hydratedEditions + session.volume.editions` / `workDetail` (falling back to `position.editionKey`) and pass it as `editionLabel`.

- [ ] **Step 6: Run SwiftPM unit, contract, and probe tests (plus hand-mutation)**

  Run:
  - `swift test --package-path clients/ios/Packages/TaiyakuKit --filter "PositionSaveContractTests|ProgressServerStubContractTests|CrossEditionOfferTests|ServerPositionOfferRoomTests"`
  - `TAIYAKU_RUN_PROGRESS_PROBES=1 swift test --package-path clients/ios/Packages/TaiyakuKit --filter CheckedPositionSaveProbeTests`
  Hand-mutate the `prepareTaiyakuReader` adoption-skip guard (restore `$0.offeredPosition.isCompleted`), verify `testPrepareTaiyakuReaderOffersUnknownNewerNonFinishInOtherEdition` fails, then restore and re-run until green.

- [ ] **Step 7: Commit**

  ```bash
  git add clients/ios/Packages/TaiyakuKit/
  git commit -m "Refuse and offer cross-edition non-finish positions on iOS"
  ```

---

### Task 4: iOS newly adopted finish notice on open and `priorWasFinished` reread suppression

**Files:**
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/AppRouter.swift:700-790,7800-8525` (`TaiyakuReaderPreparation`, `prepareTaiyakuReader`)
- Modify: `clients/ios/Packages/TaiyakuKit/Sources/AppUI/ReaderProgressSession.swift:225-245,380-420,565-755,815-905` (`ReaderPositionGate`, `ReaderProgressSession`)
- Create: `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AdoptedFinishNoticeTests.swift`

**Interfaces:**
- Consumes: `PendingPositionOffer`, `ReconciledOfferDestination`, and `ServerPositionOffer` from Task 3.
- Produces:
  - `TaiyakuReaderPreparation` fields: `priorWasFinished: Bool`, `adoptedFinishPosition: ReadingProgress?`, `adoptedFinishOffer: PendingPositionOffer?` (all defaulted for call-site compatibility).
  - `ReaderPositionGate.dismiss(keepServer: Bool = false, now: Date = Date()) -> Action` (when `keepServer == true`, settles `.offering` → `.settled`/`.unread` and returns `.none` with zero saves).
  - `ReaderProgressSession` handling of `priorWasFinished` and `adoptedFinishPosition` / `adoptedFinishOffer`.

- [ ] **Step 1: Write failing tests in `clients/ios/Packages/TaiyakuKit/Tests/AppUITests/AdoptedFinishNoticeTests.swift`**

  Cover every spec case and Review Focus items #4 and #5:
  1. `testNewlyAdoptedFinishShowsNoticeAndAcceptJumpsToLastPageWithZeroPuts`: `serverReadState = .inProgress`, server returns finish `fin1` → `prepareTaiyakuReader` sets `priorWasFinished == false`, `adoptedFinishPosition?.isCompleted == true`, `adoptedFinishOffer?.offeredSaveID == "fin1"`, writes `0` rows to `pending_position_offers` SQLite table; `ReaderProgressSession.opened` presents `"Finished on another device. Go to the last page"`; tapping accept records `fin1` known and sends `0 PUTs`.
  2. `testNewlyAdoptedFinishDismissOnUnmovedOpenSendsZeroPutsAndNextTurnStartsReread` (Review Focus #4): tapping `×` while `!gate.hasMoved && !hasBeenScrolled()` clears the pill, records `fin1` known, sends `0 PUTs`, leaves server finished; turning to page 2 afterward sends `PUT` with `knew` containing `fin1` (`204`).
  3. `testNewlyAdoptedFinishTurnAfterOfferStartsRereadWhileEarlierScrollIgnored` (Review Focus #4): a scroll with `began <= offeredAt` leaves the offer open and sends `0 PUTs`; a turn with `began > offeredAt` dismisses the pill and sends the new page with `fin1` in `knew`.
  4. `testNewlyAdoptedFinishCloseWithoutAnsweringSendsZeroPutsAndNextOpenIsSilent`: after the pill draws (`markOfferDrawn()`), closing sends `0 PUTs`, keeps server finished, and reopening sees `priorWasFinished == true` with no banner.
  5. `testNewlyAdoptedFinishOnOldServerWithoutSaveIDs`: `usesCheckedSaves == false`, `priorServerReadState != .finished`, server returns finish with `save == nil` → `adoptedFinishPosition != nil`, `adoptedFinishOffer == nil`, notice shows, dismiss on unmoved open sends `0 PUTs`.
  6. `testAlreadyFinishedVolumeSuppressesBannerAcrossAllRereadPaths`: `priorServerReadState == .finished` (covering local finish, local `markVolume(_:completed: true)`, and `reconcileServerReadStates(.finished)`):
     - normal open (`follows: true`) → no banner;
     - late-open (`followsServer: false`, simulating `LocalBookOpeningRace.onLatePrepared`) → no banner and `0` rows in `pending_position_offers`;
     - early-scroll comic (`hasBeenScrolled() == true`) → no banner;
     - cross-edition reread (`explicitEditionKey: "en"` when `raw` holds the finish) → `raw`'s finish is recorded known on open so turn 1 in `en` gets `204` with no banner.
  7. `testLandAtEndOnFinishedEditionShowsNoBanner`: `session.landAtEnd == true` on the finished edition (`isPositionOnScreen(finish) == true`) → no banner.
  8. `testWaitingTurnConflictTakesPrecedenceOverPriorWasFinished` (Review Focus #5): volume has a `needsSync = 1` waiting turn AND `priorServerReadState == .finished` → `pendingOffersByEdition` still delivers the conflict offer rather than suppressing it.
  9. `testLateServerFinishOnLocalBookAtPage100KeepsStandardDismiss`: `!follows` (`followsServer: false`) with `priorServerReadState == .inProgress` shows the offer; tapping `×` sends page 100 (standard dismiss).

- [ ] **Step 2: Run failing tests**

  Run: `swift test --package-path clients/ios/Packages/TaiyakuKit --filter AdoptedFinishNoticeTests`
  Expected: FAIL to compile / fail assertions.

- [ ] **Step 3: Implement `TaiyakuReaderPreparation` & `prepareTaiyakuReader` in `AppRouter.swift`**

  - Add `priorWasFinished: Bool = false`, `adoptedFinishPosition: ReadingProgress? = nil`, `adoptedFinishOffer: PendingPositionOffer? = nil` to `TaiyakuReaderPreparation`.
  - Capture `priorServerReadState = (try? catalogStore.fetchVolume(id: volume.id, includeEPUB: false))?.serverReadState ?? volume.serverReadState` before reconciling or updating `CatalogStore`.
  - After resolving `resolvedEditionKey`, populate `adoptedFinishPosition` and (when `usesCheckedSaves`, `let saveID = newest.save`) `adoptedFinishOffer` when `priorServerReadState != .finished`, `let newest = remotePositions.first`, `let finish = adoptedProgress[newest.edition]`, `finish.isCompleted`, and `pendingOffersByEdition[resolvedKey] == nil`. Do not persist `adoptedFinishOffer` to `pending_position_offers`.

- [ ] **Step 4: Implement `ReaderPositionGate` and `ReaderProgressSession` changes**

  - `ReaderPositionGate.dismiss(keepServer: Bool = false, now: Date = Date()) -> Action`: when `keepServer == true`, guard `offer != nil`, call `settle()`, return `.none`.
  - `ReaderProgressSession`:
    - Add `private var isAdoptedFinishNotice = false` (cleared on `readerMoved` answering offer, edition switch, `acceptOffer`, `dismissOffer`, `close`).
    - In `opened(with:followsServer:)`:
      1. Keep `pendingOffersByEdition[editionKey]` check first.
      2. When `preparation.priorWasFinished`: record `preparation.remotePositions.first` (when `end != nil`) alongside the opened edition via `recordOpenedServerPositions`; when `!follows`, suppress offering an adopted finish (`server.isCompleted == true`) and settle cleanly instead.
      3. When `let finish = preparation.adoptedFinishPosition`: if `gate.place?.editionKey == finish.editionKey && isPositionOnScreen(finish)`, record known and settle silently; otherwise set `isAdoptedFinishNotice = follows`, and deliver `preparation.adoptedFinishOffer` (without calling `persistCheckedOffer`) or `gate.answered(.newer(finish), isOnScreen: false, followsServer: false)` on old servers.
    - In `dismissOffer()`: when `isAdoptedFinishNotice && !gate.hasMoved && !hasBeenScrolled()`, mark drawn if needed, clear `activePendingOffer` and `isAdoptedFinishNotice`, mark shown, and call `perform(gate.dismiss(keepServer: true), answeringOffer: false)`.

- [ ] **Step 5: Run SwiftPM tests, simulator UIKit tests, and hand-mutate**

  Run:
  - `TAIYAKU_SKIP_LOOPBACK_TESTS=1 swift test --package-path clients/ios/Packages/TaiyakuKit`
  - Simulator run for `AppUITests` and `ReaderOnScreenTests` (see `clients/ios/README.md`).
  Hand-mutate `keepServer: true` → `keepServer: false` in `dismissOffer()` and the `priorWasFinished` guard in `opened(with:)`, confirm `AdoptedFinishNoticeTests` fails on both mutations, then restore and re-run until green.

- [ ] **Step 6: Commit**

  ```bash
  git add clients/ios/Packages/TaiyakuKit/
  git commit -m "Show adopted-finish notice on iOS open without disturbing rereads"
  ```

---

### Task 5: Docs, live scratch-library check, and full local gate

**Files:**
- Modify: `docs/status.md` (close `O930`, update open/closed counts and prose counts)
- Modify: `docs/notes.md` (add dated O930 section with test & live-check measurements)
- Modify: `docs/guide/reading.md:165-180` (update cross-edition conflict rule & banner copy)
- Modify: `clients/ios/README.md:145-165` (update cross-edition conflict rule, banner copy, and adopted-finish notice)

**Interfaces:**
- Consumes: All code and tests from Tasks 1–4.

- [ ] **Step 1: Update `docs/guide/reading.md` and `clients/ios/README.md`**

  - `docs/guide/reading.md`: note that a save is also checked against an unknown newer position in another edition (not just a finish), and list the cross-edition banner copy (`Continue from page … (<edition>)`, `Continue from …% (<edition>)`, `Continue in <edition>`).
  - `clients/ios/README.md`: update the "Another device read on or finished" bullet to cover non-finish cross-edition offers with edition labels and cross-edition/cross-media jumps, and add a bullet for opening a volume newly finished on another device (`0 PUTs` on accept/dismiss/close, silent rereads once already finished on this device).

- [ ] **Step 2: Run a live `taiyaku serve` check against a scratch copy of a real library**

  Start `taiyaku serve --web web/dist` against a scratch copy of a multi-edition library (CBZ + EPUB) under `${XDG_STATE_HOME:-$HOME/.local/state}/agents/taiyaku/o930/scratch/`:
  1. Verify cross-edition non-finish refusal (`409`) and acceptance once `knew` includes the newer edition's save id (via HTTP / browser).
  2. Verify cross-edition offer banner copy and acceptance in the built web app.
  3. Record exact observed commands, responses, and counts for `docs/notes.md`.

- [ ] **Step 3: Update `docs/status.md` and `docs/notes.md`**

  - `docs/status.md`:
    - Mark `O930` `[x]` with what shipped for cross-edition opening and iOS newly adopted finish notices, and explicitly note Decision 4 and same-screen waiting-turn handling settled by-design; update the closed list, open counts in both places, and Rust + web test counts (verified by running the suites and `node scripts/status-test-count.mjs`).
  - `docs/notes.md`: add `"Cross-edition opening check and iOS adopted-finish notice (O930, 2026-12-19)"` with exact test counts, probe results, hand-mutations, and live scratch-server observations.

- [ ] **Step 4: Run full local gate and comment guard**

  Run (logging long output to `${XDG_STATE_HOME:-$HOME/.local/state}/agents/taiyaku/o930/scratch/`):
  - `scripts/check-all.sh` (verify last line `all green` or explicit `NOT MEASURED` list; ensure web `browser` project runs)
  - `node scripts/check-comments.mjs`
  - `swift test --package-path clients/ios/Packages/TaiyakuKit` (including loopback tests) + iOS Simulator `AppUITests` & `ReaderOnScreenTests`
  - Verify every figure/symbol/claim added to `docs/status.md` and `docs/notes.md` against actual code and command output.

- [ ] **Step 5: Commit docs**

  ```bash
  git add docs/status.md docs/notes.md docs/guide/reading.md clients/ios/README.md
  git commit -m "Document O930 cross-edition check and iOS adopted-finish notice"
  ```
