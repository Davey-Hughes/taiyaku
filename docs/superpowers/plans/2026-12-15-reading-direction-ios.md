# iOS reading direction implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let people pick library defaults and series exceptions that survive relaunch, offline reading and device changes.

**Architecture:** Resolve locally from catalog identity and cached preferences. Persist explicit edits separately from derived directions. Only verified Taiyaku accounts use the [server plan's wire contract](2026-12-15-reading-direction-server.md#wire-contract-for-both-plans); run S2 before the protocol tests.

**Tech Stack:** Swift, SwiftUI, UIKit, GRDB, Swift Testing, XCTest/Xcode.

**Spec:** [Reading direction by library and series](../specs/2026-12-15-ios-reading-direction-design.md)

## Global Constraints

- All paths below are relative to `clients/ios/Packages/TaiyakuKit` unless marked repository root. Use existing module boundaries and platform guards.
- Resolve series → agreement among explicit visible library choices → account/device global. No dependence on entry point or network availability.
- Keep existing device direction (new installations RTL). OPDS and imports stay local. Never change `work.reading`, EPUB behavior or web preferences.
- Run `swift test --package-path clients/ios/Packages/TaiyakuKit --filter Direction` from repository root for each Swift red/green step. For UIKit-only suites use the simulator command in I5 with the relevant suite names. Verify the named tests ran. Hand-mutate each new test's defect and restore before committing just the task's files.

## Review Focus

- A pin equal to today's inherited direction survives a change to the parent (I1).
- A direct OPDS stream cannot give an unrelated title its override, even after a richer crawl (I2).
- A legacy download with no catalog cannot change the direction of every download (I2).
- A lost response followed by a newer local choice and an account switch cannot acknowledge or upload the wrong edit (I3–I4).
- Turning on instant turns after a series override cannot alter another series' direction (I5).

## File map and sequence

I1 owns pure types. I2 owns catalog and download identity. I3 owns the durable queue and wire codec. I4 coordinates them; I5 connects the reader and controls. Use new files under `Sources` and matching `Tests` below; keep orchestration in `AppUI`, with no new dependency from `Storage` to `TaiyakuAPI`.

### Task I1. Resolve without writing a preference

**Files:** Create `Sources/CoreModels/DirectionChoice.swift` and `Tests/CoreModelsTests/DirectionChoiceTests.swift`; reuse `ReadingDirection` from `ReaderPreferences.swift`.

**Interfaces:** `DirectionTarget` cases `global`, `library(Int)`, `series(Int)`, `work(slug: String)`, `localSource`, `localSeries(String)`, `localTitle(String)`. `DirectionContext` carries `target: DirectionTarget?` and `libraries: Set<DirectionTarget>`. Source/account scope lives outside these keys. `DirectionChoice` exposes `override: ReadingDirection?`, `inherited: ReadingDirection`, `effective: ReadingDirection`.

- [ ] Write `directionInheritance` with global RTL: `[] → rtl`, `[ltr, unset] → ltr`, `[ltr, ltr] → ltr`, `[rtl, ltr] → rtl`; repeat conflict with LTR global. In `directionPinSurvivesParentChange`, pin RTL while inherited RTL, change parent to LTR, assert `effective == .rtl` and `inherited == .ltr`; clearing yields LTR.
- [ ] Run the filtered command above; confirm missing resolver or incorrect fallback.
- [ ] Implement `DirectionContext.resolve(global: ReadingDirection, choices: [DirectionTarget: ReadingDirection]) -> DirectionChoice`. Ignore unconfigured libraries and unrelated choices. Unknown target permits no stored override. Make value types `Codable`, `Hashable`, `Sendable`.
- [ ] Run filtered tests; expect both cases green. Commit `Resolve reading direction from explicit choices`.

### Task I2. Identify the same series wherever it opens

**Files:** `Sources/Storage/{DatabaseManager,CatalogStore,DownloadStore}.swift`, `Sources/DownloadEngine/DownloadManager.swift`, `Sources/OPDSClient/OPDSAdapter.swift`, `Sources/AppUI/AppRouter.swift` (`refreshSourceInternal`, imports, direct open, enqueue and downloaded fallback), new `Sources/AppUI/DirectionIdentity.swift`. Add `DirectionIdentityTests.swift` in `Tests/{StorageTests,OPDSClientTests,AppUITests}`.

**Interfaces:** Consume I1. Expose `CatalogStore.directionLibraryIDs(forSeriesID: String, sourceID: String) throws -> Set<Int>` and `DownloadRecord.directionContext: DirectionContext?`. `DirectionIdentity.context(for: Volume, source: Source, download: DownloadRecord?) -> DirectionContext` uses the catalog first, then saved context, then a safe source-specific fallback. Build remote targets in AppUI; non-Taiyaku contexts always include `.localSource`.

- [ ] Test `directionMembershipIsSeriesWide`: two libraries with disjoint volumes in one series give both IDs even after scoped detail refresh. Assert `directionUnfiled` maps by work slug. `directionDownloadRecovery`: v7 row with no metadata has nil target, a catalog refresh backfills it, later missing catalog retains it. `directionOPDSIdentity`: stream and download agree; two ungrouped publication IDs differ; later crawl context replaces the standalone target without pinning siblings. Test local grouped imports and two independent standalones.
- [ ] Run filtered tests; expect missing identity or shared placeholder failure.
- [ ] Append v8 nullable download context in GRDB. Thread it through both enqueue paths and record decoding. Read all series memberships from `upsertTaiyakuLibraries`' projections, including synthetic unfiled series. Use `TaiyakuClient` remote ID and slug helpers in AppUI. Refresh saved contexts from complete catalog snapshots; never replace them from search results or a scoped fetch.
- [ ] Extract `OPDSAdapter.seriesID(sourceID: String, publication: OPDSPublication, contextID: String?, contextTitle: String?) -> String` from `normalize`. Prefer existing catalog grouping to partial direct metadata; reuse for raw enqueue and direct streaming. Use `localSeriesID` or a stable individual ID for imports. Leave placeholder-backed sessions without a known target session-only.
- [ ] Run filtered tests; expect identity, migration and relaunch cases green. Commit `Keep direction identity across reader entry points and downloads`.

### Task I3. Persist choices and retry the exact same write

**Files:** Create `Sources/CoreModels/DirectionSync.swift`, `Sources/Storage/DirectionStore.swift`, `Sources/TaiyakuAPI/DirectionAPI.swift`; modify `Sources/Storage/DatabaseManager.swift` and `Sources/TaiyakuAPI/TaiyakuClient.swift` at `authorizedRequest`. Add `Tests/StorageTests/DirectionStoreTests.swift` and `Tests/TaiyakuAPITests/DirectionAPITests.swift`.

**Interfaces:** `DirectionScope` is local by source ID or remote by source ID, normalized server URL and verified user ID. `DirectionSnapshot`, `DirectionEntry`, `DirectionWrite` implement the shared contract. `TaiyakuClient` provides `fetchDirectionUserID() async throws -> Int`, `fetchDirections() async throws -> DirectionSnapshot`, `putDirection(_ write: DirectionWrite) async throws`. `DirectionStore` methods below throw on storage errors.

- [ ] Test `directionWireContract` against `docs/contracts/reading-direction.json` from repository root, including explicit null encoding and no local targets. Mock `/api/me`, GET, PUT and 204. `directionPendingClearSurvivesRestart`: clear an LTR pin offline, reopen GRDB, apply an old snapshot, assert no pin and identical retry bytes. `directionAckIsExact`: queue a newer RTL edit before that clear returns; acknowledging the clear leaves RTL queued with a higher dispatch sequence. Test `directionLocalEditsNeverQueue` and `directionRegroupRetiresOldPin` (regroup then ungroup; no stale pin).
- [ ] Run filtered tests; verify failures name the missing store and client behavior.
- [ ] Append v9 for scoped clean choices, writer and counter, frozen request, and coalesced pending edits. Implement `edit(_ target: DirectionTarget, direction: ReadingDirection?, scope: DirectionScope, seed: Bool = false)`, `freezeNext(in: DirectionScope) -> DirectionWrite?`, `acknowledge(_ write: DirectionWrite, in: DirectionScope)`, `replaceClean(_ snapshot: DirectionSnapshot, in: DirectionScope)` and `choices(in: DirectionScope) -> [DirectionTarget: ReadingDirection]`. Persist before upload, overlay queued edits over frozen then clean choices. Promote acknowledged ordinary writes to clean until refreshed. Use a new writer if a queue is recreated.
- [ ] Store local-only edits without an outbox. Retire old OPDS standalone choices on authoritative regrouping from I2. Implement the three authorized API methods and explicit wire coding; distinguish unsupported GET from rejected PUT, offline and account mismatch.
- [ ] Run filtered tests; require contract, queue and migration cases green. Commit `Persist scoped direction edits and support the sync contract`.

### Task I4. Coordinate account sync and migration

**Files:** New `Sources/AppUI/DirectionCoordinator.swift` and `Tests/AppUITests/DirectionCoordinatorTests.swift`. Integrate in `Sources/AppUI/AppRouter.swift` (`AppEnvironment`, `saveSource`, source removal, `refreshSourceInternal`) and `clients/ios/App/AppDependencies.swift` (`handleSceneDidBecomeActive`, repository root).

**Interfaces:** Use I1–I3. Expose `@MainActor DirectionCoordinator` with `choice(for: DirectionContext, source: Source) -> DirectionChoice`, `set(_ direction: ReadingDirection?, for: DirectionTarget, source: Source) throws`, `sync(source: Source) async` and `isLocalOnly(_ source: Source) -> Bool`. Observe cached values from settings; never await sync to open a volume.

- [ ] Use a shared mock server with two stores. `directionTwoDevices` seeds legacy LTR versus new RTL, edits different keys, clears offline, relaunches and reconnects; both clients must converge. `directionLostAck` loses A's 204, lets B change the same key, retries A, then checks B's choice wins. A fresh offline edit delivered last wins instead. Hold a response across `saveSource` with the same source ID but a new URL or account; assert no stale apply or cross-account replay.
- [ ] Test `directionOlderServerUpgrade`: GET 404 after successful `/api/me` gives local-only mode; refresh after upgrade seeds untouched targets only, preserving remote clears. Timeouts preserve pending edits. PUT 404 drops only the rejected target. Verify no preference traffic for OPDS or imports, and foreground sync even inside the catalog cooldown.
- [ ] Run filtered tests; expect missing coordinator or sync failure.
- [ ] Preserve `ReaderPreferences.readingDirection` as the local default and initial global seed; never overwrite it with an account value. Cache verified bindings and invalidate on connection/account replacement. Verify `/api/me` before sending and match snapshot owner. Fence callbacks by source generation. On a never-synced unsupported server keep edits locally, seed only for the same verified identity on upgrade. Stage explicit edits before first capability detection separately from legacy seeds. Never reinterpret temporary outages as lack of support.
- [ ] Serialize sync per account, triggering on edit, foreground and refresh. Use I3's durable frozen request, coalesce subsequent edits by target, acknowledge exact 204s, stop on transient errors and fetch the canonical snapshot after draining. Replace clean rows, overlay pending clears and edits, discard rejected targets. Handle source/account invalidation before continuing each request. Do not block catalog refresh on sync failure.
- [ ] Run filtered tests; require both simulated devices to agree after the final refresh. Commit `Sync reading direction per verified Taiyaku account`.

### Task I5. Expose the choices and isolate reader sessions

**Files:** `Sources/AppUI/{SettingsView,SeriesDetailView,AppRouter}.swift`, new `Sources/AppUI/DirectionSettingsView.swift`, `Sources/ReaderEngine/MangaReaderView.swift`, new `Tests/AppUITests/DirectionSessionTests.swift`, `Tests/ReaderEngineTests/DirectionReaderTests.swift`, and repository-root `clients/ios/README.md`.

**Interfaces:** Add `directionContext: DirectionContext` and opening `directionChoice: DirectionChoice` to `ReaderSession`. Pass `directionChoice: DirectionChoice` and `onDirectionChange: (ReadingDirection?) -> Void` to `MangaReaderView`. Use I4's setter for known targets; session-only changes never call it.

- [ ] Test `directionEntryParity` through normal entry, Continue Reading, search, direct stream, download fallback and both volume handoffs. Assert a subsequent volume honors the pin and opening a different series follows its own libraries. `directionReaderIsolation` changes direction then layout and instant turns: device default and other series stay unchanged. `directionLivePage` pins and resets on a spread; assert same page, mirrored navigation/filmstrip, and unchanged edition mapping and progress slots. A remote refresh affects next open only.
- [ ] Run the filtered command for portable cases. For UIKit cases run `xcodebuild test -scheme TaiyakuKit-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -parallel-testing-enabled NO -only-testing:AppUITests/DirectionSessionTests -only-testing:ReaderEngineTests/DirectionReaderTests CODE_SIGNING_ALLOWED=NO` from the package directory. Confirm the missing session behavior fails.
- [ ] Snapshot I4's result at `makeReaderSession` and all direct constructors. In `mangaReaderContent` seed a copy of reader preferences; persist only changed layout and instant-turn fields. Split `directionButton` from `notifyPreferencesChange`; apply explicit menu actions immediately via `setReadingDirection`, preserving page. Snapshot the inherited value for Automatic. Do not use the effective direction for sidecar mapping.
- [ ] Replace the Settings picker with account and local sections showing source names, global defaults, library or source choices and local-only status. In the series toolbar and reader offer `Automatic (RTL)` or `Automatic (LTR)`, `Right-to-left`, `Left-to-right`. Show `Use global (RTL)` or `Use global (LTR)` for libraries. Label scope as series, title, or `This session only`. Hide this control for EPUBs.
- [ ] Document inheritance, account sync, offline and OPDS behavior. Re-run the portable and simulator cases, then `swift test --package-path clients/ios/Packages/TaiyakuKit` at repository root. Require actual executed tests and zero failures. Commit `Choose library defaults and series direction in the iOS reader`.

## Integration checks

- [ ] From repository root run `xcodegen generate --spec clients/ios/project.yml` and `xcodebuild -project clients/ios/Taiyaku.xcodeproj -scheme Taiyaku -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build`, then repeat for `iPad Pro 13-inch (M5)`. Require successful builds.
- [ ] With a real library on two devices or simulators, pin a series offline, reconnect, refresh the other device, clear it there and verify inheritance on the first. Check unrelated OPDS streams, standalone downloads, spreads and progress. Record actual observations outside the working tree.
- [ ] Copy `web/node_modules` into the worktree if needed. Run `scripts/check-all.sh` at repository root before push with output in a scratch log. Check its exit status and quote its exact last line. Review the full branch diff before a PR.
