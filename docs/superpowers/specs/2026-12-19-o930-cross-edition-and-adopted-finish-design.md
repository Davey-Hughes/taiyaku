# Cross-edition opening check and iOS adopted-finish notice (O930)

`O930` tracked four remaining edge cases from
[`2026-12-16-checked-position-saves-design.md`](2026-12-16-checked-position-saves-design.md)
and iOS sweep PR 1 (`#479`). This design fixes the two user-facing gaps and
closes the other two as settled by-design:

1. **Cross-edition opening (fix):** An old or waiting turn in edition A can no
   longer silently overwrite which edition a volume opens on ahead of a newer
   non-finish place in edition B.
2. **Newly adopted finish on iOS (fix):** Opening a volume on iOS that was
   finished on another device since this device last knew now surfaces the
   existing `"Finished on another device. Go to the last page"` offer instead
   of silently dropping the reader on page 1 where the next turn erases the
   finish.
3. **Offline finish over a newer non-clear place (keep by-design):** Preserves
   Decision 4 as reaffirmed in
   [`2026-12-18-server-clear-tracking-design.md`](2026-12-18-server-clear-tracking-design.md)
   (`O928`); unknown mark-as-unread clears remain protected by `O928`.
4. **Same-screen waiting turn on iOS (keep by-design):** A server position
   already visible on the same spread or vertical strip as a waiting turn is
   treated as on screen rather than raising a redundant offer that would not
   move the view.

## Goals, non-goals, and anti-goals

**Goals:**
- A checked save (`knew` present) cannot become the volume's newest position
  unless it knew the volume's current newest position in *any* edition,
  whether finished or in progress.
- Both web and iOS classify an unknown newest non-finish position in another
  edition as an offer (`409` → `offer`), label cross-edition non-finish offers
  with the target edition, and jump cleanly to the offered edition (including
  across comic and EPUB editions in mixed-media works).
- On iOS, when opening a volume whose server state was not already known
  finished on this device (`priorServerReadState != .finished`), adopting a
  finished position from the server shows `"Finished on another device. Go to
  the last page"` instead of silently resetting to page 1.
- Dismissing that adopted-finish notice on the unmoved landing page settles
  the reader without sending `PUT` (keeping the volume finished until the user
  actually turns a page); tapping the offer jumps to the last page with zero
  `PUT`s; turning a page after the offer is drawn knowingly starts a reread.
- Keep zero SQLite schema migrations on both server and iOS, and add no new
  wire fields to `PUT /api/works/{work}/progress`.

**Non-goals:**
- Changing Decision 4 for non-clear races: first-send finishes still omit
  `knew` and replace a newer in-progress place elsewhere (while remaining
  blocked by unknown `O928` clears).
- Changing same-screen waiting-turn handling in `ReaderPositionGate` /
  `ReaderProgressSession`.
- Adding a web opening notice for volumes finished elsewhere (web already
  opens finished volumes on their last page rather than resetting to page 1).
- Fixing `O929` (web tab closed during its first turns).

**Anti-goals:**
- Breaking normal rereads on iOS: a volume the user finished on this device,
  marked read on this device, or already saw as finished after a catalog
  refresh (`serverReadState == .finished`) must open straight to page 1 with
  no banner.
- Reintroducing a spurious offer when switching editions inside a reader
  that opened normally at the volume's newest position (that edition's save
  was already recorded as known).
- Breaking cross-media mixed works (comic + EPUB under one work) by
  formatting an EPUB block index as a comic page number or a comic slot as
  `0%`.

## Approaches

### Cross-edition opening

- **Option 1A — Refuse saves that do not know the volume's newest position in
  *any* edition (chosen).** Extend `saves::judge` and `classifyRefusal` from
  "unknown newest *finish* in another edition" to "unknown newest position in
  another edition". Reuses the existing `409` envelope, offer banner, and
  cross-edition jump machinery on both web and iOS; requires no schema
  migration and no clock comparison. Reverses spec Decision 1: a save in
  edition A made without seeing a newer save in edition B now surfaces an
  offer instead of silently writing both.
- **Option 1B — Keep Decision 1 and clamp `updated` below `newest.updated`
  (rejected).** Server-only with no new offers, but silently discards the
  user's intent when they genuinely switched editions offline, and
  manipulating 1-second integer `updated` timestamps is brittle under ties and
  distorts API timestamps read by legacy clients.

### iOS newly adopted finish notice

- **Gate on `priorServerReadState != .finished` + newly adopted finish
  (chosen).** Surfaces the existing `"Finished on another device. Go to the
  last page"` pill only when this device did not already know the volume was
  finished (e.g. tapped a stale Continue Reading or in-progress series card
  before refreshing, or a late server answer arrived after opening locally).
  Volumes finished locally, marked read locally, or already shown as finished
  after a catalog refresh open straight to page 1 with no banner.
- **Show a banner on every open of a finished volume (rejected).** Punishes
  intentional rereads and volumes marked read on the same device.
- **Open finished volumes on their last page on iOS like web (rejected).**
  Changes iOS's established reread-from-page-1 behaviour for every finished
  volume, even those finished locally.

## What davey decided vs. design calls

**Decided by davey:**
1. Build Option 1A for cross-edition opening (`saves::judge` + shared contract
   + web + iOS).
2. Fix newly adopted finish opens on iOS using the existing `"Finished on
   another device"` offer.
3. Keep Decision 4 (offline finish over a newer non-clear place) and
   same-screen waiting-turn handling as by-design, and close `O930`.

**Design calls (made here, flagged for review):**
1. **Single PR** updating Rust, `docs/contracts/position-saves.json`, web, and
   iOS together so all three suites stay locked to the shared contract.
2. **No wire capability flag on `PUT`.** Keeping `PUT` unchanged avoids
   permanent protocol cruft for a single-release transition window. A
   pre-O930 iOS app hitting an O930 server in the specific cross-edition
   non-finish race is bounded to 2 resends (`resendCount < 2`) and resolves
   once the app updates or the user opens the newer edition; cached web tabs
   cap at `MAX_CONFLICT_RESENDS = 2` and resolve on reload.
3. **Cross-edition non-finish banner copy includes the target edition label**
   when `offered.edition != currentEdition`:
   - Same-edition comic/book: unchanged (`"Continue from page N"` /
     `"Continue from P%"`).
   - Cross-edition same-media (and cross-media on iOS where page/percent is
     mapped): `"Continue from page N (<label>)"` /
     `"Continue from P% (<label>)"` using the edition's non-empty display
     label (falling back to edition key).
   - Cross-media on web (where the comic reader lacks EPUB blocks and the book
     reader lacks comic slots): `"Continue in <label>"`.
   - Finish offers (same or cross-edition): unchanged (`"Finished on another
     device. Go to the last page"`).
4. **Adopted-finish notice dismiss does not write `PUT` on an unmoved open.**
   When the reader opened without moving (`isAdoptedFinishNotice == true &&
   !gate.hasMoved && !hasBeenScrolled()`, whether at page 1 or at a synced
   place in another edition/media kind with no waiting local turn), tapping `×`
   dismisses the pill and settles the gate with zero `PUT`s so the finish
   remains intact until the user actually turns a page. (When `!follows`—e.g. a
   local book already opened at page 100 before a late server finish arrived—or
   after user movement, tapping `×` keeps standard dismiss behaviour.)
5. **Do not persist an adopted-finish notice to SQLite `pending_position_offers`.**
   Unlike a `409` refusal with a waiting `needsSync = 1` row, there is no
   unsynced local turn to protect, and `prepareTaiyakuReader` has already
   updated `CatalogStore` `serverReadState = .finished` so the card displays
   Finished immediately if the user closes before the pill renders.
6. **Web `BookReader.tsx` seeds `atIndex: 0` on a `carriedEdition` counterpart
   resume.** When `carriedEdition` opens a book via `counterpart` from
   `positions[0]` (`!endsOnOpening && resumed && !sameEdition`), `landedAtStored`
   is `true` (matching comic `App.tsx`'s `carriedEdition` handoff) so turn 1 in
   the carried edition does not pop a spurious offer for the counterpart place
   the reader already opened at.
7. **Keep existing `recordOfferDrawn` / `markOfferDrawn` scoping unchanged.**
   Web keeps recording `answer.slice(start)`; iOS keeps recording only
   `offer.offeredPosition` (preserving
   `testRecordOfferDrawnDoesNotMarkUnseenOlderEditionsKnown`). In the rare
   3-way race where both `B` (newest) and `A` (current edition) changed unseen
   on another device, dismissing `B` on iOS surfaces `A`'s own conflict rather
   than silently overwriting `A`; in the normal 2-way race where `A` is known,
   dismissing `B` saves in one `PUT`.
8. **Keep `prepareTaiyakuReader`'s `isBookTarget` selection unchanged.** A newly
   adopted cross-media finish (e.g. EPUB finished while comic was local) does
   not force a mode switch on open; it surfaces `"Finished on another device.
   Go to the last page"`, and tapping the offer switches modes cleanly via
   `ReconciledOfferDestination`.

## Part 1: Cross-edition newest-position check

### Server (`taiyaku-library::saves`)

In `crates/taiyaku-library/src/saves.rs::judge`:

- Keep `landed(own, save)` (`Verdict::Landed`) and
  `clear_unknown(cleared, knew_clear)` (`Verdict::Refuse`) first, unchanged.
- Replace the cross-edition finish arm:
  ```rust
  (_, Some(newest)) if newest.end.is_some() && !known(newest) => Verdict::Refuse,
  ```
  with:
  ```rust
  (_, Some(newest)) if !known(newest) => Verdict::Refuse,
  ```
- Drop the now-subsumed `(_, Some(newest)) if overtaken && !known(newest) => Verdict::Refuse`
  arm (retained behaviour: `(_, None) if overtaken || !knew.is_empty() => Verdict::Refuse`).
- Leave `saves::judge_unlisted` unchanged (Decision 4).
- An older unknown position in another edition (`positions[1..]`) still does
  not block a save when `own` and `positions[0]` are both known.
- Narrowed grants remain safe: `put_checked_progress` passes `sent_in` (only
  positions visible to this account), so a hidden edition can never be
  `newest` and can never trap a narrowed reader.

### Shared contract (`docs/contracts/position-saves.json`)

Update the `server` and `client` tables:

- **Server cases:**
  - Change `"a newer place in another edition"` (`stored: [raw/r2, en/w1]`,
    `knew: { en: [w1], raw: [r1] }`) from `write` to `refuse`.
  - Add `"a known newer place in another edition"` (`stored: [raw/r2, en/w1]`,
    `knew: { en: [w1], raw: [r2] }`) → `write`.
  - Add `"an older unknown place in another edition"` (`stored: [en/w1, raw/r2]`,
    `knew: { en: [w1] }`) → `write`.
  - Add `"first save in an edition over unknown place in another edition"`
    (`stored: [raw/r1]`, `put: en/p2`, `knew: {}`) → `refuse`.
- **Client refusal classifier (7-row priority order):**
  Replace `newestUnknownFinishOther` with:
  ```
  newestUnknownOther =
    newest != nil && newest.edition != save.edition && !isKnown(newest.edition, newest.save)
  ```
  - **Row 3 (`acceptOnScreen`):** `thisUnknown && thisPos.onScreen && !newestUnknownOther` → `acceptOnScreen(thisPos)`.
  - **Row 4 (`offer`):** if `newestUnknownOther` → `offer(newest)`; else if `thisUnknown` → `offer(thisPos)`.
  - Rows 1, 2, 5, 6, 7 are unchanged.
- **Updated/added client cases:**
  - `"cleared this edition, open reader"` (`answer: [raw/r2]`, `knew: { en: [w1] }`, `openReader: true`): now `offer(raw/r2)`. Add a companion case with `knew: { en: [w1], raw: [r2] }` → `resend(dropEditions: ["en"])` to keep Row 6 covered when `raw/r2` is known.
  - `"cleared this edition, waiting turn"` (`answer: [raw/r2]`, `knew: { en: [w1] }`, `openReader: false`, `cleared: null`): now `offer(raw/r2)`. Add a companion case with `knew: { en: [w1], raw: [r2] }` → `drop` to keep Row 6 waiting-turn coverage.
  - `"overtaken by newer place in another edition, still newest"` and `"overtaken, no longer newest"` (`answer: [raw/r2, en/w1]`, `knew: { en: [w1] }`): now `offer(raw/r2)`. Add Row 7 overtaken cases where `raw/r2` *is* in `knew` (`isNewest: true` → `resend([])`, `isNewest: false` → `drop`) so Row 7 stays pinned.
  - `"unknown clear with other-edition non-finish, open reader"` (`answer: [raw/r2]`, `cleared: "c1"`, `knew: {}`, `knewClear: null`, `openReader: true`): now `offer(raw/r2)`.
  - Add `"unknown non-finish in another edition while this edition is known"` → `offer(raw/r2)`.
  - Add `"unknown non-finish in another edition while this edition is also unknown on screen"` → `offer(raw/r2)`.
  - Add `"older unknown non-finish in another edition, this edition known"` (`answer: [en/w1, raw/r2]`, `knew: { en: [w1] }`) → `resend([])`.

### Web (`web/src/`)

- **`positionSaves.ts`:** Update `classifyRefusal` to use `newestUnknownOther`
  (dropping `newest.finished`). `markOfferDrawn` already records
  `answer.slice(start)` (learning `newest` and any older entries) and drops
  missing `refusedEdition` ids.
- **`PositionConflictBanner.tsx`:** Extend `ConflictOfferCopy`:
  - `{ kind: 'comic-page'; page: number; editionLabel?: string }` →
    `"Continue from page ${page}"` or `"Continue from page ${page} (${editionLabel})"`.
  - `{ kind: 'book-percent'; percent: number; editionLabel?: string }` →
    `"Continue from ${percent}%"` or `"Continue from ${percent}% (${editionLabel})"`.
  - `{ kind: 'other-edition'; editionLabel: string }` →
    `"Continue in ${editionLabel}"` (for cross-media non-finish offers).
  - `{ kind: 'finished' }` → unchanged.
- **`App.tsx` (comic reader):**
  - When building `ConflictOfferCopy` for a non-finish offer:
    - If `offered.edition` is a book edition (`detailEdition?.book === true`
      or not present in `current.editions`): use
      `{ kind: 'other-edition', editionLabel }`.
    - Otherwise compute `page` from `allSlots(current.resolver, offered.edition)`
      and set `editionLabel` only when `offered.edition !== current.state.authority`.
  - `acceptConflictOffer` already navigates to `/book/<work>` for book
    editions (both finish and non-finish) and switches `authority`, `slot`,
    `viewing`, and `previous` for comic editions.
  - Opening seed (`posSession.seed`) is unchanged: normal opens (`landedAtStored`)
    already seed `positions[0..]` as known so switching editions inside the
    reader sends `knew` with the opened edition and receives `204`.
- **`BookReader.tsx` (book reader):**
  - When building `ConflictOfferCopy` for a non-finish offer:
    - If `!Object.hasOwn(book.editions, offered.edition)`: use
      `{ kind: 'other-edition', editionLabel }`.
    - Otherwise compute `percent` from `book.editions[offered.edition].blocks`
      and set `editionLabel` only when `offered.edition !== place.edition`.
  - In `acceptConflictOffer`, remove the `offered.end !== undefined &&` gate
    on the cross-media comic navigation branch so non-finish comic offers
    navigate to `/read/<work>` too.
  - Update `landedAtStored` from
    `!endsOnOpening && resumed && sameEdition && opening.block === saved.slot`
    to `!endsOnOpening && resumed && (!sameEdition || opening.block === saved.slot)`
    so a `carriedEdition` volume handoff that already resumed at `saved`'s
    `counterpart` block seeds `atIndex: 0` (matching `App.tsx`) instead of
    popping a spurious cross-edition offer on turn 1.

### iOS (`clients/ios/Packages/TaiyakuKit/`)

- **`CoreModels/PositionSaves.swift`:** Update `classifyRefusal` to use
  `newestUnknownOther` (dropping `$0.finished`).
- **`AppUI/AppRouter.swift`:**
  - `prepareTaiyakuReader`: replace `newestUnknownFinishOther` with
    `newestUnknownOther` (dropping `&& newest.end != nil`).
  - `prepareTaiyakuReader` adoption loop: skip adopting a remote position when
    `pendingOffersByEdition` already holds a cross-edition offer targeting
    that edition (`$0.offeredPosition.editionKey == position.edition && $0.offeredPosition.editionKey != $0.refusedEditionKey`, dropping the
    `&& $0.offeredPosition.isCompleted` restriction) so `validMerged` keeps
    opening on the refused waiting edition with the cross-edition offer.
  - `readServerPosition`: drop `newest.end != nil` when checking whether
    `positions.first` is an unknown newest position in another edition.
  - `ReconciledOfferDestination.resolve` already supports non-finish
    cross-edition and cross-media jumps (`sameModeTarget`, `switchBookEdition`,
    `switchToBookMode`, `switchToComicMode`) with `0 PUTs`.
- **`ReaderEngine/ServerPositionOffer.swift` & `AppRouter.swift` (`serverPositionOffer`):**
  - Allow passing an optional `editionLabel: String?` (set only when
    `!position.isCompleted && position.editionKey != currentActiveEditionKey`,
    resolved from the edition's non-empty display label or key).
  - Format non-finish titles as `"Continue from page N (<label>)"` or
    `"Continue from P% (<label>)"` when `editionLabel` is provided; keep
    same-edition and finished titles unchanged.
- **Test stub (`ProgressServerStub`):** Update its checked-save rule to match
  `saves::judge` (verified by `ProgressServerStubContractTests`).

## Part 2: iOS newly adopted finish notice on open

### Detection in `prepareTaiyakuReader`

1. Before reconciling positions or updating `CatalogStore.setServerReadState`,
   capture `priorServerReadState`:
   ```swift
   let priorServerReadState = (try? catalogStore.fetchVolume(id: volume.id, includeEPUB: true))?.serverReadState
       ?? volume.serverReadState
   ```
2. After the adoption loop, determine whether this open newly discovered a
   finish from another device:
   - `priorServerReadState != .finished`
   - `let newest = remotePositions.first`
   - `let adoptedFinish = adoptedProgress[newest.edition]`, with
     `adoptedFinish.isCompleted == true`
   - `let resolvedKey = resolvedEditionKey ?? newest.edition`
   - No `pendingOffersByEdition[resolvedKey]` already exists (a waiting-turn
     conflict offer already takes precedence).
3. Record the result on `TaiyakuReaderPreparation`:
   - `priorWasFinished: Bool` (`priorServerReadState == .finished`).
   - `adoptedFinishPosition: ReadingProgress?` (set to `adoptedFinish` when
     all conditions above hold; `nil` otherwise).
   - `adoptedFinishOffer: PendingPositionOffer?` (populated when
     `usesCheckedSaves == true`, `let saveID = newest.save`, using
     `refusedEditionKey: resolvedKey`, `offeredPosition: adoptedFinish`,
     `offeredSaveID: saveID`, `answerPositions: answerEntries`,
     `seqFloor: observationSeqFloor`, `offeredClearedID: remoteClearedID`;
     `nil` on old servers where `usesCheckedSaves == false`).
   - Do **not** write `adoptedFinishOffer` to SQLite `pending_position_offers`.

### Delivery & lifecycle in `ReaderProgressSession` and `ReaderPositionGate`

In `ReaderProgressSession.opened(with: preparation, followsServer:)`:

- Check `pendingOffersByEdition[editionKey]` first (unchanged: waiting-turn
  conflicts take precedence).
- **When `preparation.priorWasFinished == true`** (volume was already finished
  on this device via local read, local "Mark as Read", or catalog refresh, and
  no `pendingOffersByEdition` exists for this edition):
  - Suppress the `!follows` offer branch when `server.isCompleted == true`
    (for example, a downloaded EPUB losing `LocalBookOpeningRace` via
    `onLatePrepared`, or a downloaded comic scrolled before
    `prepareTaiyakuReader` returns): record the server's finished position
    known and settle silently without raising a banner or persisting an offer.
  - On open (`follows == true` or `!follows` with no non-finish conflict), if
    `preparation.remotePositions.first` is a finish (`end != nil`), include it
    in `recordOpenedServerPositions` alongside any opened edition position so
    rereading in *another* edition (such as `explicitEditionKey: "en"` or comic
    mode when an EPUB edition holds the finish) never pops a spurious
    `"Finished on another device"` on turn 1.
- **When `preparation.adoptedFinishPosition` is non-nil** (meaning
  `priorWasFinished == false` and a newly adopted finish was discovered):
  - Determine `follows = followsServer && !opensAtOwnPlace && !hasBeenScrolled() && !gate.hasMoved`.
  - If `gate.place?.editionKey == finish.editionKey && isPositionOnScreen(finish)`
    (e.g., `session.landAtEnd == true` opening on the finished edition's last
    page): record the opened position as known (on checked-save servers) and
    settle silently with no banner.
  - Otherwise, present the finish notice without marking the save known until
    drawn:
    - Set `isAdoptedFinishNotice = follows` (true when opening without local
      movement or explicit jump; false when `!follows`, such as a late server
      response arriving after a local book already opened at page 100 or after
      the user scrolled). Clear `isAdoptedFinishNotice` on any move, edition
      change, accept, dismiss, or close.
    - On checked-save servers (`let offer = preparation.adoptedFinishOffer`):
      deliver `offer` via `gate.answered(.conflicting(offer.offeredPosition), isOnScreen: false, followsServer: false)`
      without persisting it to `pending_position_offers`.
    - On old servers (`usesCheckedSaves == false`): deliver
      `gate.answered(.newer(finish), isOnScreen: false, followsServer: false)`.
- Track all user actions on the notice:
  1. **Pill draws (`markOfferDrawn`):** Records `offer.offeredSaveID` (and
     `offeredClearedID`) as known via `recordOfferDrawn(offer)` and clears
     `unshownPositions` for the offered edition.
  2. **User taps `"Finished on another device. Go to the last page"` (`acceptOffer`):**
     Ensures `markOfferDrawn()`, clears `isAdoptedFinishNotice`, settles
     `gate`, and navigates via `ReconciledOfferDestination.resolve` to the
     last page (`landAtEnd: true`) with `0 PUTs`.
  3. **User taps `×` (`dismissOffer`):**
     - When `isAdoptedFinishNotice == true && !gate.hasMoved && !hasBeenScrolled()`:
       ensures `markOfferDrawn()`, clears `activePendingOffer` and
       `isAdoptedFinishNotice`, and settles `gate` **without** returning
       `.saveAndSend` (`0 PUTs`). The volume remains finished on the server
       until the user actually turns a page; once they turn a page, `gate` is
       `.settled` and sends the new page with `finishSaveID` in `knew`.
     - Otherwise (`!follows`, user already moved/scrolled, or normal conflict
       offer): existing `gate.dismiss()` behaviour (sends the current page).
  4. **User turns a page (`readerMoved` with `began > offeredAt`):**
     Existing `.offering` turn handling clears `isAdoptedFinishNotice` and the
     offer, ensures `markOfferDrawn()`, and sends the new page with
     `finishSaveID` in `knew` (starting a reread). A scroll already under way
     (`began <= offeredAt`) stays ignored (`hasDriftedUnderOffer`), protecting
     the finish.
  5. **User closes reader without answering (`close`):**
     Clears `isAdoptedFinishNotice`; sends `0 PUTs`; if `wasOfferDrawn` is
     true, marks the finish known/shown (`acceptCheckedOffer` without
     overwriting the finish) so subsequent opens stay banner-free.

### Exclusions verified

- Finished by reading to the end on this device: `adoptedProgress[edition]` is
  `nil` and `priorServerReadState == .finished` → no banner.
- Marked Read on this device (`markVolume(_:completed: true)`):
  `priorServerReadState == .finished` → no banner.
- Catalog refreshed after another device finished (`reconcileServerReadStates`):
  `priorServerReadState == .finished` (card already showed Finished) → no
  banner.
- Going back to previous volume (`landAtEnd == true`) in the finished edition:
  `isPositionOnScreen(finish)` is true → no banner.

## Verification

- **Contract (`docs/contracts/position-saves.json`):** Verified identically by
  Rust (`taiyaku-library::saves`), Web (`web/tests/positionSaves.test.ts`),
  and iOS (`PositionSaveContractTests` and `ProgressServerStubContractTests`).
- **Rust:** Unit tests in `saves::tests` and route tests in `routes::tests`
  for unknown/known newest non-finish in another edition, older unknown
  non-finish in another edition, narrowed grant hiding a newer edition, and
  first-send finish still obeying Decision 4.
- **Web:**
  - `positionSaves.test.ts`: all updated/added contract cases.
  - `jsdom` tests for `PositionConflictBanner`, comic `App`, and `BookReader`:
    cross-edition non-finish offer copy (same-media with label, cross-media
    `"Continue in <label>"`), accepting same-media and cross-media non-finish
    offers (switching edition or navigating `/read` ↔ `/book`), dismissing to
    send current edition with `newest` in `knew`, and `BookReader`
    `carriedEdition` counterpart handoff seeding `atIndex: 0` without a
    spurious offer on turn 1.
  - `browser` project (`positionSaves.browser.test.tsx`): cross-edition
    non-finish offer banner end-to-end.
- **iOS:**
  - SwiftPM tests: `PositionSaveContractTests`,
    `ProgressServerStubContractTests`, `CheckedPositionSaveProbeTests` (3,000+
    randomized multi-device sequences including cross-edition non-finish
    races), and `ReaderProgressSession` / `AppEnvironment` tests covering:
    - Cross-edition non-finish refusal in `prepareTaiyakuReader`,
      `readServerPosition`, and live `409` (including cross-edition label and
      cross-media jump).
    - Newly adopted finish open: shows `"Finished on another device"` when
      `priorServerReadState != .finished`; accept jumps to last page with `0
      PUTs`; dismiss on unmoved open (`!gate.hasMoved && !hasBeenScrolled()`)
      sends `0 PUTs` and subsequent turn sends `PUT` with finish in `knew`;
      turn after `offeredAt` starts reread; scroll under way before
      `offeredAt` does not erase finish; close sends `0 PUTs`; no banner when
      `priorServerReadState == .finished` across normal open, marked-read
      local EPUB late-open (`!follows`), refreshed comic early-scroll
      (`!follows`), and cross-edition reread (`explicitEditionKey` / mixed
      media), or when `landAtEnd == true` on the finished edition.
  - iOS Simulator UIKit tests (`AppUITests` / `ReaderOnScreenTests`): banner
    presentation and dismiss/accept on comic and book readers.
- **Live check & gate:** Run `scripts/check-all.sh` (including browser
  project), hand-mutate key checks, and drive both web and iOS against a live
  `taiyaku serve` over a scratch copy of a real library before merging.
- **Docs:** Update `docs/status.md` (close `O930`, noting Decision 4 and
  same-screen waiting turn settled by-design, and update open counts),
  `docs/notes.md`, and `docs/guide/reading.md` if reader banner copy is
  described there.

## Left to the builder

Exact Swift/TypeScript helper and property names (such as
`adoptedFinishPosition` / `isAdoptedFinishNotice` / `keepServerOnLanding`),
how edition labels are threaded into `ServerPositionOffer` and
`ConflictOfferCopy`, test fixture structure, and commit sequencing within the
PR.
