# Library groups on iOS (PR 3) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The iOS app draws each account's library groups, opens a group as one library, and arranges groups and libraries with the same powers as the web.

**Architecture:** Each refresh stores the server's groups and one grid per group in new tables beside the library ones. A new `LibraryScope` case reads them. The volumes of a group are the union of its libraries' volumes, which the app already stores per library. The editor is an object the app environment owns for each server; it saves through a queue with the web's rules and writes each answer to the cache.

**Tech Stack:** Swift, SwiftUI, GRDB, Swift Testing; iOS 17.0 minimum. No new dependency, no server or web change.

**Spec:** `docs/superpowers/specs/2026-12-18-library-groups-design.md` ("iOS", "The arrangement", "Anti-goals"). **Contract:** `docs/contracts/library-arrangement.json`. **Closes:** O932.

Line numbers are at main `9944336c`. `P` is `clients/ios/Packages/TaiyakuKit`; `AR` is `P/Sources/AppUI/AppRouter.swift`; `LV` is `P/Sources/AppUI/LibraryView.swift`; `CS` is `P/Sources/Storage/CatalogStore.swift`; `TC` is `P/Sources/TaiyakuAPI/TaiyakuClient.swift`.

## Calls this plan makes, for the owner to check

1. **Compact chips: one menu chip per group.** The Manga chip opens a menu of "All in Manga", Volumes and Raw, as a multi-library OPDS server's chip does today. Libraries in no group keep their own chip, and all stand in the arrangement's order. The cost is a second tap to reach a library inside a group.
2. **Sidebar: the group's name opens it, a chevron at the row's end collapses it.** Its libraries are indented under it. With several sources, this sits inside the server's section.
3. **The editor is one flat list per server.** Every row has a drag handle. Each group ends in a thin line, so a drop above the line is in the group and a drop below it is not. A menu on each row does the same moves without dragging.
4. **It is called "Arrange Libraries", in Settings → Library.** The spec says beside Reading Direction, which now sits in Reader Defaults; since #543 there is a Library section, and this belongs there.
5. **A group that goes away while open falls back to All**, as a library that goes away does on iOS. The web's "No such group" answers a bookmark, and the app has none.
6. **A series opened from a group loads once per library of the group that holds it** (`?library=N`), not once with `?group=G`. The app stores volumes per library, so the union is exact and a library's own page stays right. All the answers are stored together or none is.
7. **A long name is cut with an ellipsis**: one line in the sidebar, and at most 220 pt in a chip. The editor shows it whole.

## Global Constraints

- Migration `v20_library_groups` (claimed 2026-12-22; it becomes v19 only if the coordinator says this PR merges before page matching).
- A name is trimmed of Unicode White_Space (U+0085 is stripped, U+FEFF is kept), counted in `unicodeScalars`, at most 100, and clashes under ASCII case folding only. Compare `unicodeScalars`, never `String ==`, which uses canonical equivalence. A save holds at most 1000 groups.
- A new group is sent with no `id` key. A group id is only ever read together with its source.
- Never show one account another account's groups or ids. Never let one device's save silently undo another's. Never draw a visible library twice or leave it out. Nothing shifts under the finger when a save lands.
- Exact copy:
  - Status: `Saving…`, `Saved.`, `These libraries were changed elsewhere, so this shows them as they are now.`, `This change was not saved.`, `This change was not saved: {the server's words}.`
  - Refused names: `a group needs a name`, `a group name is at most 100 characters`, `` a group is already called `{name}` ``, `an arrangement holds at most 1000 groups`
  - Read-only: `This server can't be reached, so its libraries can't be arranged now.` Too old: `This server is too old to arrange libraries. Update it first.` Any other failure: `The arrangement was not loaded: {reason}`
  - Description: `The order and groups of this account's libraries, here and on the web.`
- Comments say why, with no history (`scripts/check-comments.mjs`). Say "directory", never "folder". Commit messages are plain sentences with no prefix and no AI credit. Test data uses the contract's library names.
- For every new test, apply the defect it names by hand and watch it fail (`docs/ci.md`, "Hand-mutation, and the two ways it lies"). Each task lists its mutations.
- Test with `swift test --no-parallel --package-path P --scratch-path ~/.local/state/agents/taiyaku/library-groups/scratch/spm --filter <suite>`. Single suites and builds need no turn on the Mac; a whole-package run needs the coordinator's. Subagents delete nothing.

## Review Focus

1. **A server's key is replaced with another account's, and both accounts have a group 1.** The old groups, their tiles, their collapse and an open group scope are gone before the next refresh. Test: Task 3, `replacingTheAccountDropsItsGroups`.
2. **A refresh that began before a save finishes after it.** The saved arrangement stays; the rest of the refresh is stored. Test: Task 7, `anOlderRefreshKeepsTheSavedArrangement`.
3. **A series page is open from a group that is then deleted, here or on the web.** The page shows the series unscoped, not an empty list. Test: Task 4, `aSeriesPageOutlivesItsGroup`.
4. **The reader leaves Settings while one save is out and another waits.** Both go. Test: Task 7, `leavingTheEditorKeepsItsQueue`.
5. **A volume is marked read offline, and its series sits in two of the group's libraries.** The group's tile counts it once. Test: Task 2, `aVolumeInTwoLibrariesCountsOnce`.

## Files

| File | Responsibility |
| --- | --- |
| Create `P/Sources/CoreModels/LibraryArrangement.swift` | Items, name rules, and the layout the sidebar, chips and offline editor share |
| Create `P/Sources/TaiyakuAPI/LibraryArrangementAPI.swift` | `GET` and `PUT /api/me/library-arrangement` |
| Create `P/Sources/AppUI/LibraryArrangementDraft.swift` | The editor's rows and moves, pure |
| Create `P/Sources/AppUI/LibraryArrangementEditor.swift` | The save queue, one per server |
| Create `P/Sources/AppUI/LibraryGroups.swift` | `AppEnvironment` extension: groups, collapse, storing an answer, group grids |
| Create `P/Sources/AppUI/ArrangeLibrariesView.swift` | The Settings screen |
| Modify `Models.swift`, `TaiyakuDTOs.swift`, `TC`, `DatabaseManager.swift`, `CS` | Group rows, status, grids, migration, scoped reads |
| Modify `AR`, `LV`, `LibrarySearch.swift`, `SeriesDetailView.swift`, `SettingsView.swift`, `DirectionCoordinator.swift` | Scope, sidebar, chips, search, series page, entry, account id |

Keep edits to `AR` and `LV` small: other iOS lanes are changing both.

---

### Task 1: The arrangement model and its API

**Files:** Create `LibraryArrangement.swift`, `LibraryArrangementAPI.swift`, `P/Tests/CoreModelsTests/LibraryArrangementTests.swift`, `P/Tests/TaiyakuAPITests/LibraryArrangementAPITests.swift`. Modify `TaiyakuDTOs.swift:18-26`, `Models.swift:115`.

**Produces:**
```swift
public struct LibraryArrangementGroup: Sendable, Equatable { public var id: Int?; public var name: String; public var libraries: [Int] }
public enum LibraryArrangementItem: Sendable, Equatable, Codable { case group(LibraryArrangementGroup); case library(Int) }
public struct LibraryArrangement: Sendable, Equatable, Codable { public var revision: Int; public var items: [LibraryArrangementItem] }
public enum LibraryGroupName {
    public static func trimmed(_ name: String) -> String
    public static func refusal(_ name: String, among others: [String]) -> String?   // the server's sentence, checked in its order
}
public struct TaiyakuLibraryGroup: Sendable, Equatable, Identifiable { id: String; sourceID: String; remoteID: Int; name: String; position: Int }
public enum TaiyakuLibraryEntry: Sendable, Equatable { case group(TaiyakuLibraryGroup, [TaiyakuLibrary]); case library(TaiyakuLibrary) }
public enum TaiyakuLibraryLayout {   // every library exactly once; empty groups only when asked for
    public static func entries(libraries: [TaiyakuLibrary], groups: [TaiyakuLibraryGroup], keepingEmptyGroups: Bool) -> [TaiyakuLibraryEntry]
}
public enum LibraryArrangementAnswer: Sendable, Equatable { case stored(LibraryArrangement); case conflict(LibraryArrangement); case refused(String) }
extension TaiyakuClient {
    public static func groupID(sourceID: String, remoteID: Int) -> String                 // "<sourceID>:group:<remoteID>"
    public func fetchLibraryArrangement() async throws -> LibraryArrangement?              // nil on 404
    public func saveLibraryArrangement(base: Int, items: [LibraryArrangementItem]) async throws -> LibraryArrangementAnswer
}
```
`TaiyakuLibrary` gains `groupID: String? = nil`. `TaiyakuLibraryStatusDTO` gains `arrangement: [LibraryArrangementItem]?`.

- A group's `position` is its index among all top-level items. The layout puts each group at its position and fills the other places with the libraries in no group, by `sortOrder`. A library whose `groupID` names no given group is at the top level.
- The status decodes its arrangement leniently: an item of an unknown kind is skipped, and a malformed arrangement reads as nil. It must never fail a refresh. The `GET` and `PUT` answers decode strictly.
- 401 throws `TaiyakuAPIError.unauthorized`; a 400 is `.refused` with the text body; any other status throws `httpStatus`. Both requests reject a foreign redirect, as `performDirectionRequest` does (`DirectionAPI.swift:159-181`).

- [ ] Write the tests, loading the contract as `DirectionAPITests.swift:81-90` does:
  - `everyReadCaseLaysOutAsTheContractSays`: for each of `arrangements`, the layout with empty groups equals `expect.items`; without them no group is empty; the libraries read in order equal `expect.libraries`.
  - `everySaveSendsTheContractsBodyAndReadsItsAnswer`: for each of `saves.cases`, the sent JSON equals `save` (no `id` key for a new group) and the answer decodes to 200, 409 or 400.
  - `aRefusedNameSaysTheServersSentence`: each 400 name case gives the contract's sentence; `Äpfel` beside `äpfel`, and 100 `𝄞`, are allowed; a decomposed `é` beside a composed one is allowed.
  - `aStatusWithAnUnknownItemStillDecodes`, `aStatusWithoutAnArrangementDecodes`, `anOldServerHasNoArrangement` (404 gives nil).
- [ ] Run them and see them fail; implement; run them and see them pass.
- [ ] Mutations: count `name.count`; compare with `==`; fold with `lowercased()`; encode `"id": null`; leave a library with a dangling `groupID` out.
- [ ] Commit: `Read and save an account's library arrangement on iOS`

### Task 2: Store the groups and read a group's series

**Files:** Modify `DatabaseManager.swift` (after :661), `CS` (:114-156 needs no entry; :444-486, :1195-1341, :1533, :1925-2040, :2130-2235, :2279-2395, :2566-2720, :3149-3374), `Models.swift`. Test: create `P/Tests/StorageTests/LibraryGroupStorageTests.swift`.

**Consumes:** `TaiyakuLibraryGroup`, `TaiyakuLibrary.groupID`, `LibraryArrangementItem`.

**Tables**, all `sourceID` columns cascading from `sources`:
- `taiyaku_library_groups`: `id` TEXT PK, `sourceID`, `remoteID` INTEGER, `name`, `position` INTEGER; unique (`sourceID`, `remoteID`).
- `taiyaku_libraries.groupID`: nullable, references `taiyaku_library_groups` ON DELETE SET NULL, indexed.
- `taiyaku_group_series`: `groupID` (cascade), `seriesID` (cascade), `sourceID`, then the columns of `taiyaku_library_series` as they stand after v17; PK (`groupID`, `seriesID`), index on `seriesID`.

A table of its own, because rows in `taiyaku_library_series` are counted as libraries by `recalculateSeriesCounts` and by the `lv_other.libraryID != ?` tests.

**Produces:**
```swift
public struct TaiyakuGroupSeriesMembership: Sendable, Equatable   // TaiyakuLibrarySeriesMembership's fields, groupID for libraryID
upsertTaiyakuCatalog(…, groups: [TaiyakuLibraryGroup] = [], groupSeries: [TaiyakuGroupSeriesMembership] = [], arrangementIsCurrent: (@Sendable () -> Bool)? = nil, …)
public func fetchTaiyakuLibraryGroups(sourceID: String? = nil) throws -> [TaiyakuLibraryGroup]
public func storeLibraryArrangement(_ items: [LibraryArrangementItem], sourceID: String) throws -> Set<String>   // groups whose set of libraries changed
public func replaceGroupSeries(sourceID: String, groupIDs: Set<String>, series: [Series], memberships: [TaiyakuGroupSeriesMembership], shouldWrite: @escaping @Sendable () -> Bool) async throws
public func clearLibraryGroups(sourceID: String) throws
public func upsertSeriesDetails(sourceID: String, details: [(libraryID: String, series: Series, volumes: [Volume], editions: [Edition])], shouldWrite: @escaping @Sendable () -> Bool) async throws   // one transaction
// fetchSeries, fetchVolumes, fetchContinueReading and fetchVolumeSearchMetadata each gain: taiyakuGroupID: String? = nil
```

- When `arrangementIsCurrent` answers false inside the write, the stored groups, group series, `groupID`s and `sortOrder`s stay, a library new to the store goes last, and everything else is written.
- Replace the `libraryID` argument of the scope predicate and join with a private `VolumeScope { case library(String), group(String) }`: a group matches `libraryID IN (SELECT id FROM taiyaku_libraries WHERE groupID = ?)`. The group join must give one row per volume: take the membership of the group's first library by `sortOrder` that holds it.
- A group's tile takes cover, counts, author and order from `taiyaku_group_series`. A book's author is that row's, with no fallback.
- Add `recalculateGroupCounts(seriesID:db:)`, called from `recalculateSeriesCounts` and `upsertSeriesDetails`: when every library of the group that holds the series has its volumes stored, unread and finished are counted over the union. Otherwise the tile keeps the server's count until the next refresh. A book's group rows follow its library rows (:3222-3231).

- [ ] Write the tests:
  - `v20AddsGroupsToAnExistingDatabase`, as `testV17OPDSLibrariesMigrationOnExistingDatabase` (`StorageTests.swift:2943`): libraries keep their rows with no group.
  - `aGroupListsASeriesOnceWithTheServersCounts`: a series in Volumes (3 volumes) and Raw (2) with a group row of 4 is listed once, with 4.
  - `aGroupsVolumesAreTheUnionOfItsLibraries`: shared volumes once, none from a library outside the group.
  - `aVolumeInTwoLibrariesCountsOnce`: marking it finished takes one from the group's unread count and one from each library's.
  - `aPartlyLoadedSeriesKeepsTheServersCount`.
  - `continueAndStatusFiltersFollowTheGroup`: Continue, Unread, In Progress and Downloaded each leave out a volume that only a library outside the group holds.
  - `storingAnArrangementReportsTheGroupsItChanged`: a rename and a reorder report none; a move reports both groups; a deleted group's libraries go to the top level.
  - `aStaleArrangementIsKeptOutOfARefresh`, `clearingGroupsKeepsLibraries`, `deletingASourceDeletesItsGroups`.
- [ ] See them fail; implement; see them pass; run all of `StorageTests`.
- [ ] Mutations: drop the first-library choice in the join (duplicate rows); count per library and add; ignore `arrangementIsCurrent`; report every group as changed.
- [ ] Commit: `Store library groups and their series on iOS`

### Task 3: Fetch the groups at each refresh, and drop them with the account

**Files:** Modify `TC:62-91`, `:299-311`, `:848-1003`; `AR:1713-1751`, `:2546-2583`, `:3245-3304`; `DirectionCoordinator.swift`. Create `LibraryGroups.swift`. Test: `TaiyakuAPITests.swift` beside :248; create `P/Tests/AppUITests/LibraryGroupTests.swift`.

**Produces:** `fetchLibraryGrid(libraryID: Int? = nil, groupID: Int? = nil)`; `searchLibrary(query:libraryID:groupID:)`; `TaiyakuClient.fetchGroupSeries(sourceID: String, groups: [TaiyakuLibraryGroup]) async throws -> (series: [Series], memberships: [TaiyakuGroupSeriesMembership])`; `TaiyakuCatalogSnapshot.groups` and `.groupSeries`; `AppEnvironment.taiyakuLibraryGroups: [TaiyakuLibraryGroup]`, `taiyakuLibraryGroup(id:)`; `DirectionCoordinator.verifiedUserID(forSourceID: String) -> Int?`.

- Library and group grids share the pool of 6 requests. A group with no listed library is stored without a request. A group grid that fails fails the refresh, as a library's does; a 404 skips it. A series only a group grid lists is added to `series`, by the code the library grids use.
- In `storeSource`, when the URL or kind changed, or the credentials did and it is not the same Basic user, call `clearLibraryGroups` before `reloadFromStore()`.

- [ ] Write the tests:
  - `aRefreshFetchesOneGridPerGroupThatHasLibraries`: for the contract's second read case, the requests are the status, the whole grid, one per library and `?group=7` and `?group=8`; the empty group of the fourth case sends none. No request holds both `library` and `group`.
  - `aServerWithoutGroupsClearsStoredOnes`.
  - `replacingTheAccountDropsItsGroups`: account A's group 1 is stored and open; its key is replaced by account B's; before any refresh there is no group, no group tile, and the scope is All. After B's refresh, group 1 is B's.
  - `theSameBasicUserKeepsItsGroups`: only the password changed.
- [ ] See them fail; implement; see them pass. Existing request-count tests must pass unchanged.
- [ ] Mutations: skip the clear; send `library` with `group`; fetch empty groups.
- [ ] Commit: `Fetch an account's library groups at each refresh on iOS`

### Task 4: Open a group: grid, Continue, search and series page

**Files:** Modify `AR:339-344` and its switches at `:1754`, `:1864`, `:1919`, `:2841`, `:3207`; `AR:1834`, `:2151-2190`, `:3045-3165`; `LV:427`, `:457`, `:466`, `:603`, `:780-799`, `:811`, `:852`, `:1131`, `:1471`; `LibrarySearch.swift:259-382`; `SeriesDetailView.swift:38-97`, `:349-352`, `:1126-1193`. Test: `LibraryGroupTests.swift`, `LibrarySearchTests.swift`, `LibrarySortFilterTests.swift`.

**Produces:** `LibraryScope.taiyakuGroup(sourceID: String, groupID: String)`; `SeriesDetailView(series:taiyakuLibraryID:taiyakuGroupID:)`; `refreshSeriesDetail(series:taiyakuLibraryID:taiyakuGroupID:userInitiated:)`; `LibrarySearchLookup.Target.groupID: Int?`.

- A group answers each switch as a library does: server order is offered, the title is its name, refreshing refreshes its server. `reconcileSelectedLibraryScope` sends a group that is gone, or that holds no library, to All.
- **These compile without the new case, so nothing flags them:** the scoped book cover (`AR:2152`, `:2163`), `activeTaiyakuLibraryID` (`LV:780`), and the search picker, which says "This Group" (`LV:1131`). Empty states say "This group".
- The series page loads each of the group's libraries that has a `taiyaku_library_series` row for the series, or all of them if none has. It fetches all, then stores all with `upsertSeriesDetails`; one failure stores nothing. Progress and cleared places reconcile over the volumes of all the answers, each volume once.
- A page whose group no longer resolves reads and refreshes unscoped.

- [ ] Write the tests:
  - `aGroupScopeShowsItsGridAndContinue`, `aBookTileInAGroupUsesTheGroupsCover`, `aGroupOffersServerOrder`.
  - `searchingAGroupSendsTheGroup`: the request holds `group=7` and no `library`; a hit outside the stored group is not shown.
  - `aSeriesInAGroupLoadsFromEachLibraryThatHoldsIt`: requests for 11 and 12, none for 15; the page lists the union.
  - `oneFailedLibraryStoresNothing`.
  - `aSeriesPageOutlivesItsGroup`, `aGroupThatGoesAwayFallsBackToAll`, `aGroupLeftWithNoLibraryFallsBackToAll`.
- [ ] See them fail; implement; see them pass; run `LibrarySearchTests`, `LibrarySortFilterTests` and `LibrarySpeedTests`.
- [ ] Mutations: use the volume's cover in a group; store after each answer; send no `group`; leave the gone group's page scoped.
- [ ] Commit: `Open a library group on iOS`

### Task 5: Draw the groups in the sidebar

**Files:** Modify `AR:347-422`, `:2636`, `:10360-10418`; `LibraryGroups.swift`. Test: `OPDSLibraryNavigationTests.swift` or `LibraryGroupTests.swift`.

**Produces:** `SidebarLayoutModel.TaiyakuSection.entries: [TaiyakuLibraryEntry]` (without empty groups); `AppEnvironment.isLibraryGroupCollapsed(_ group: TaiyakuLibraryGroup) -> Bool`, `setLibraryGroupCollapsed(_:for:)`.

- One row component draws the entries in both layouts. A group's row is a `NavigationLink` on its name and a separate chevron button of at least 44 by 44 pt, labelled `{name} libraries` with the value Expanded or Collapsed. When the open library is inside a collapsed group, the group's name is drawn in the accent.
- Collapse is kept in `UserDefaults` under `taiyaku.collapsedLibraryGroups.<sourceID>.<userID>` as the collapsed remote ids, with the user id from `verifiedUserID`. Until the id is known it is kept in memory only. Changing the source's URL or deleting the source removes its keys.

- [ ] Write the tests: `theSidebarFollowsTheArrangement` (each contract read case), `theOnlyServersGroupsSitUnderLibraries`, `severalSourcesKeepGroupsInTheirSection`, `collapseIsKeptPerAccount` (accounts 1 and 2 on one source, both with a group 1), `deletingASourceForgetsItsCollapse`.
- [ ] See them fail; implement; see them pass.
- [ ] Mutations: key without the user id; draw empty groups.
- [ ] On an iPad simulator: the name opens the group and does not collapse it, the chevron does the reverse, and VoiceOver reaches both. Keep screenshots, light and dark, with a 100-character Japanese group name.
- [ ] Commit: `Draw library groups in the iOS sidebar`

### Task 6: Reach every group from the compact chips

**Files:** Modify `LV:578-727`, `:1267-1330`, `:1967-2009`. Test: `OPDSLibraryNavigationTests.swift` beside :173.

- A group is a menu chip with the icon `rectangle.stack.fill`: `All in {group}` (the group's scope), then its libraries. Its title is the group's name, or `{group} · {library}` while one of its libraries is open. `ScopeMatch` gains `group(sourceID: String, groupID: String, libraryIDs: Set<String>)`.
- A group's name shared with another server's chip gets ` ({server})`, as a library's does. A group chip's title is at most 220 pt wide.

- [ ] Write the tests: `chipsFollowTheArrangement`, `everyLibraryAndGroupIsReachable` (the scopes of all chips and options equal All plus every group and library, each once), `aGroupsChipNamesItsOpenLibrary`, `sharedGroupNamesSayTheirServer`.
- [ ] See them fail; implement; see them pass. Mutations: leave the group's own option out; match on the group's scope only.
- [ ] Screenshots on an iPhone simulator: long name, open menu, light and dark.
- [ ] Commit: `Show library groups in the compact library chips`

### Task 7: The editor's rows and its save queue

**Files:** Create `LibraryArrangementDraft.swift`, `LibraryArrangementEditor.swift`; modify `LibraryGroups.swift`, `AR:3245-3304`. Test: create `P/Tests/AppUITests/LibraryArrangementDraftTests.swift`, `LibraryArrangementEditorTests.swift`.

**Produces:**
```swift
struct LibraryArrangementDraft: Equatable, Sendable {
    enum Row: Equatable, Identifiable { case group(key: Int, id: Int?, name: String); case library(id: Int, groupKey: Int?); case groupEnd(key: Int) }
    init(items: [LibraryArrangementItem]); var rows: [Row] { get }; var items: [LibraryArrangementItem] { get }
    // nil when nothing changes
    func moving(from: IndexSet, to: Int) -> Self?
    func moving(library: Int, toGroup key: Int?) -> Self?      // a group's end; nil means the top level, just after its group
    func stepping(_ row: Row.ID, by offset: Int) -> Self?
    func addingGroup(named: String) -> Self; func renamingGroup(_ key: Int, to: String) -> Self?; func deletingGroup(_ key: Int) -> Self
    func adoptingIDs(from answer: [LibraryArrangementItem], sent: Self) -> Self
}
@MainActor @Observable final class LibraryArrangementEditor {
    enum Status: Equatable { case none, saving, saved, changedElsewhere, notSaved(String?) }
    enum Access: Equatable { case loading, editable, offline, unsupported, failed(String) }
    private(set) var draft: LibraryArrangementDraft; private(set) var status: Status; private(set) var access: Access
    private(set) var version: Int                                   // moves when the rows are replaced, not when ids are adopted
    func load() async
    func apply(_ next: LibraryArrangementDraft?, madeFrom version: Int)
}
// AppEnvironment: func libraryArrangementEditor(for source: Source) -> LibraryArrangementEditor
```

- **Moves:** a group moves with its libraries; dropped inside another group it lands after that group. Deleting a group leaves its libraries where it stood. A new group goes at the end.
- **Queue,** as `web/src/useArrangementSaves.ts:97-222`: one `PUT` out; the latest edit waits and is sent on the answer's revision, with new ids adopted. 409: draw the answer, drop the waiting edit. 400: redraw the last stored, drop the waiting edit, show the words. 5xx or no answer: redraw the last stored, read again, and say `Saved.` if the read holds the save and nothing waited; if that read fails too, `access` is `offline` or `failed`. An edit made from an older `version` is dropped with `changedElsewhere`. A later read is ignored while a save is out or when its revision is lower.
- **Lifetime:** the environment owns one editor per source, so leaving the screen stops nothing. A change of the source's address or credentials, or its deletion, discards the editor, and its late answers do nothing.
- **Offline:** the draft comes from the cache, with empty groups.
- **After a 200, a 409 or a newer read:** move the source's arrangement epoch, `storeLibraryArrangement`, `reloadFromStore()`, then fetch the grids of the groups it reports. Groups that still need grids are remembered until stored, and a fetch that a later save overtook is not stored. A catalog refresh reads the epoch before its status request and passes `arrangementIsCurrent`.

- [ ] Draft tests: `aDropAboveAGroupsEndIsInIt`, `aDropBelowAGroupsEndIsAtTheTopLevel`, `aLibraryDropsIntoAnEmptyGroup`, `aGroupMovesWithItsLibraries`, `aGroupNeverLandsInsideAGroup`, `aDropInPlaceChangesNothing`, `deletingAGroupLeavesItsLibrariesInPlace`, `everyMoveKeepsEveryLibraryOnce` (every source and target index over the contract's stored arrangement).
- [ ] Editor tests, with a fake server that can hold, lose or refuse an answer: `aSecondEditWaitsForTheFirstAnswer` (names the new group by the id it was given), `onlyTheLatestWaitingEditIsSent`, `aConflictDrawsWhatIsCurrent`, `aRefusalKeepsTheLastStored`, `aLostAnswerThatWasStoredSaysSaved`, `anEditFromReplacedRowsIsDropped`, `anAnswerThatOnlyGivesIDsKeepsAnEdit`, `leavingTheEditorKeepsItsQueue`, `aChangedAccountDiscardsTheEditor`, `theGroupLimitIsTheContracts` (`group_count`).
- [ ] Environment tests: `aSaveRedrawsTheSidebar`, `onlyChangedGroupsAreFetchedAgain`, `anOlderRefreshKeepsTheSavedArrangement`.
- [ ] See them fail; implement; see them pass.
- [ ] Mutations: send the first waiting edit; reuse the old base; apply a late answer after discarding; skip the epoch; move `version` when ids are adopted.
- [ ] Commit: `Save library arrangements from iOS one at a time`

### Task 8: The Arrange Libraries screen

**Files:** Create `ArrangeLibrariesView.swift`; modify `SettingsView.swift:60-72`. Test: `P/Tests/AppUITests/LibraryArrangementEditorTests.swift` for the snapshot; Simulator for the view.

**Consumes:** `libraryArrangementEditor(for:)`, `LibraryArrangementDraft`, `LibraryGroupName.refusal`.

- Settings → Library gains an `Arrange Libraries` row when there is a Taiyaku source. The screen is one `List` with a section per Taiyaku server, headed by its name when there are several. A testable `ArrangeLibrariesSnapshot.build(environment:)` stands outside the UIKit guard, as `DirectionSettingsSnapshot` does.
- One `ForEach` over `draft.rows` with `onMove`, in a constant active edit mode so the handles show. `groupEnd` rows are thin and cannot be moved.
- Row menu. Library: Move Up, Move Down, `Move to {group}` for each other group, `Move Out of {group}`. Group: Rename, Move Up, Move Down, Delete Group, which asks nothing. If the menu does not take taps in edit mode, use the row's swipe actions and context menu, and say so in the report.
- New Group and Rename share a small sheet: a text field, the refusal under it, and Save disabled while the name is refused. A sheet opened from rows since replaced is dropped by `version`.
- The status line is the section's footer. It keeps the room of the longest fixed sentence from the first draw, so a message moves no row.
- Offline: the cached arrangement without handles, menus or New Group, under the read-only sentence. Pulling down, and coming back to the app, try again.

- [ ] Write the snapshot tests: `theRowIsShownOnlyWithATaiyakuServer`, `eachServerHasItsSection`, `anOfflineServerIsReadOnly`, `anOldServerSaysSo`. See them fail; implement; see them pass.
- [ ] On iPhone and iPad simulators against a real server: drag a library into, within and out of a group; drag a group; make, rename and delete one; save the same account from the web in between and see the conflict sentence; stop the server and see the read-only list. Check VoiceOver, the largest text size and dark mode. Keep screenshots.
- [ ] Commit: `Arrange libraries and groups in the iOS settings`

### Task 9: Docs and the open item

**Files:** `docs/guide/reading.md:266-303`, `docs/status.md` (:174-177, the O932 row at :2432, the closed list and both counts), `docs/contracts/README.md` (the contract's row and the loaders list), the spec, `clients/ios/README.md` if a test command changed.

- [ ] The guide says how the app shows groups in the sidebar and the chips, and how to arrange them. It replaces "It does not show the groups yet, and has no editor for them."
- [ ] The spec gains italic "Changed in PR 3" lines for calls 4 and 6 above.
- [ ] Close O932 by the ritual in `AGENTS.md`, recounting at the last rebase; then `grep` for the bare `O932`.
- [ ] Commit: `Describe library groups on iOS and close O932`

### Task 10: Prove it, and Davey's try

- [ ] Ask the coordinator for a turn, then run the whole package with `--no-parallel`, the Simulator suites in `clients/ios/README.md`, and both Simulator builds.
- [ ] Against a copy of the real library, served from another machine by `scripts/try-server.mjs` from main (ask the coordinator for the port), with two accounts: compare each group's tile counts with the web's for the same account, record the refresh's request count and time with and without groups, and check that the second account sees none of the first's groups.
- [ ] Put a Release build on Davey's devices. He tries the chips, the sidebar, the editor and a long name; his changes go in before the review.
- [ ] Rebase on `origin/main`, renumber the migration if told to, run `scripts/check-all.sh --local-only` and quote its closing line.
- [ ] Whole-branch review, then a claim check of every figure and test name the docs and the PR text add. Fix every finding, nits included.
- [ ] Send the coordinator the head and the PR text for the names check, and ask Davey for his go. Title: `Draw and arrange library groups on iOS (closes O932)`.
