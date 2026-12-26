# Library groups on iOS, follow-ups: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

*Task 2 was built, tried by the owner and replaced on 2026-12-25: the chips are as the spec's paragraph of that date says. The covers' sizes were added then too.*

**Goal:** In a narrow window the first chip says which source is open and switches it, a held row in Arrange Libraries keeps round corners, and VoiceOver reads a library with its group.

**Architecture:** `CompactScopeModel.build` stays the one pure model of the chips. With two or more sources its first chip becomes a menu of the sources, and the chips after it depend on the source that is open. The corners are a finished commit, brought onto main. The VoiceOver names are labels on rows that exist.

**Tech Stack:** Swift, SwiftUI, UIKit, Swift Testing; iOS 17.0 minimum. No new dependency, no server or web change.

**Spec:** `docs/superpowers/specs/2026-12-18-library-groups-design.md` ("iOS"), which Task 2 amends with the source menu. The owner approved the menu's design on 2026-12-24 and judges its look in the app.

`P` is `clients/ios/Packages/TaiyakuKit`; `LV` is `P/Sources/AppUI/LibraryView.swift`. Line numbers are at main `16c76bc8`.

## Calls this plan makes, for the owner to check

1. **The lit chip is the one that names the open page.** The first chip is lit on All and when a whole source is open. In a group or library, that chip is lit and the first is not. For a server with one library, the library's chip is lit, as its page and the server's are the same.
2. **An OPDS source with several libraries keeps its one menu chip on All.** Once the source is chosen, its libraries are chips of their own.
3. **The first chip scrolls with the row** and is not pinned. When the open source changes, the row goes back to its start, and from there only as far as the lit chip needs.
4. **A server's name after a shared name is shown on All only.**

## Global Constraints

- Everything in the narrow layout works with one source as it does on main: no source menu, the same chips, and All named "All Libraries" while a search can be widened.
- The sidebar on a wide screen does not change to the eye.
- Exact copy: the first chip's title is `All` or the source's name; its menu is `All Libraries`, then each source by name in the order of `sources`, with a checkmark on the open one. VoiceOver: `All Libraries, source menu` and `{source}, source menu` for the chip; `{library}, in {group}` for a library in a group.
- Public API only. Nothing moves under the finger. Reduce Motion is respected.
- Comments say why, with no history (`scripts/check-comments.mjs`). Say "directory", never "folder". Commit messages are plain sentences with no prefix and no AI credit. Test data uses the names of `docs/contracts/library-arrangement.json` and made-up sources.
- For every new test, apply the defect it names by hand and watch it fail (`docs/ci.md`, "Hand-mutation, and the two ways it lies").
- Test with `swift test --no-parallel --package-path P --scratch-path ~/.local/state/agents/taiyaku/library-groups/scratch/spm --filter <suite>`. The Mac is shared: one build, test or simulator run at a time, started below a one-minute load of 40. A first build into an empty cache, a whole-package run and the gate need the coordinator's word. Subagents delete nothing.

## Review Focus

1. **A person on All taps a library far along the row.** Its source's row replaces the long one, the library's chip is lit and in view, and the first chip names the source. Tests: Task 2, `aChosenSourceHasOnlyItsOwnChips` and the `ChipStripTests` case.
2. **A search begins in a library, and is widened from the menu.** All Libraries widens the search and does not leave the library; ending the search shows the library again. Check: Task 4.
3. **The open source is removed, or loses all but one library.** One chip is lit on every page. Test: Task 2, `everyPageLightsOneChip`.
4. **A library moves into a group in Arrange Libraries.** VoiceOver's name for the row follows. Test: Task 3.

---

### Task 1: Round corners of a held row

The commit "Keep the corners of a held library or group round on iOS" is on the branch as its first change. It changes `P/Sources/AppUI/ArrangeLibrariesLayout.swift`, `ArrangeLibrariesList.swift`, `P/Tests/AppUITests/LibraryArrangementEditorTests.swift` and the spec.

**Requirements:** The held row, and the rows a group carries, lie on one card with four round corners wherever the gap is, with the shadow on that card. At the lift and the drop the corners change over 0.25 s, at once with Reduce Motion. When another device's rows replace the list during a drag, the card goes at once and leaves no wrong corners behind.

- [ ] Review the commit as it stands on main.
- [ ] Fix what the review finds. The runs and films are in Task 4.

### Task 2: The source menu

**Files:** Modify `LV` (`CompactScopeModel`, line 600; `ScopeChipStrip`, line 2047), `P/Sources/AppUI/ChipStrip.swift`, `P/Tests/AppUITests/OPDSLibraryNavigationTests.swift` (lines 233 to 480), the `ChipStripTests` suite, `docs/guide/reading.md` ("Libraries in the iOS app"), and the spec's "iOS" section (the paragraph that begins "Changed in PR 3").

**Interfaces:** `CompactScopeModel.build` keeps its signature. With two or more sources, `chips[0]` has the id `scope:sources` on every page, so that it stays one view as its title changes. Its `menuOptions` are `.all` and then `.source(sourceID:)` for each source.

**Requirements:**

| Open page | First chip | Chips after it |
|---|---|---|
| All | `All`, grid icon, lit | Every source's, as on main, but without the chip for a whole Taiyaku server that has several libraries |
| A whole source | its name, `icon(for:)` its kind, lit unless a chip after it stands for the same page | that source's groups and libraries only |
| A group or library | its source's name and icon, not lit | the same, with that group or library lit |

- An OPDS source with two or more libraries is one menu chip on All, as on main. Chosen, each of its libraries is a plain chip. An OPDS source with one library or none, a server with no library yet, and the local source have no chip after the first once chosen; the first is lit for each of their pages.
- The checkmark is on the open source also while one of its groups or libraries is open. Choosing it then opens the whole source.
- `serverSuffix` applies on All only.
- The first chip's title is cut at 220 points, as a group's is.
- In a search of an open page, All Libraries widens the search and keeps the page (`open(_:searchingAll:)`), as the chip All does on main. The first chip is not renamed by a search, so `namesAllLibraries` is for one source only.
- When the open source changes, the strip goes to its start, and from there no further than the lit chip needs. Other changes of page scroll as on main.
- With one source, everything is as on main.
- Docs: the guide's second paragraph and its sentence on widening a search describe the menu. The spec gets a paragraph for what changed and why: with every source in one row, nothing said that there were more of them to the right.

**Tests** (names say the defect they catch): `theFirstChipSwitchesSources`, `oneSourceHasNoSourceMenu`, `aChosenSourceHasOnlyItsOwnChips`, `aChosenOPDSSourceListsItsLibraries`, `theOpenSourceIsCheckedOnItsLibrariesPages`, `sharedNamesSayTheirServerOnAllOnly`; `everyPageLightsOneChip` and `everyLibraryAndGroupIsReachable` go through the new rows; one `ChipStripTests` case for the row going to its start. Tests of the chip that goes (`aServerBesideOtherSourcesHasAChipForAllOfIt`, `aServersChipHasTheIconOfItsSearchResults`, `aServersChipDiffersFromItsLibrarysOfTheSameName`) are replaced by what now holds.

- [ ] Write the model tests, see them fail, change the model, see them pass.
- [ ] Change the strip, with its test first.
- [ ] Hand-mutate each new test.
- [ ] Update the guide and the spec.
- [ ] Commit the model, the strip and the docs as one or more plain commits.

### Task 3: VoiceOver reads a library with its group

**Files:** Modify the sidebar's row for a library in a group (`P/Sources/AppUI/LibraryGroups.swift`, `AppRouter.swift` near line 11282) and the rows of Arrange Libraries (`P/Sources/AppUI/ArrangeLibrariesList.swift`, lines 146, 672 and 686), with tests in `LibraryGroupRowTests` and `LibraryArrangementEditorTests.swift`.

**Requirements:** A library in a group is read as `Volumes, in Manga` in both places. In Arrange Libraries the name follows a move into, out of or between groups, by drag and by the menu, and a rename of the group. A library in no group, a group and a server are read as on main. What is drawn does not change. Traits, actions and order stay. The guide or the spec says that no practised VoiceOver user has tested it, wherever it describes VoiceOver.

- [ ] Write the tests, see them fail, add the labels, see them pass, hand-mutate, commit.

### Task 4: Runs and looks

No app code. It uses the rig (`~/.local/state/agents/taiyaku/library-groups/scratch/rig/README.md`).

- [ ] macOS: `OPDSLibraryNavigationTests`, `LibraryArrangementDraftTests`, `LibraryArrangementEditorTests`. Simulator: `ArrangeLibrariesListTests`, `ChipStripTests`, `LibraryGroupRowTests`.
- [ ] Pictures on the iPhone, and on the iPad in a narrow window, with a server, an OPDS source of several libraries and local imports: the menu open and closed on All, a whole source, a group, a library; a long source name; the largest text size; dark; a search begun in a library, widened and ended.
- [ ] Films of a held row: a group in dark; a group at the largest text size; a group held at the edge over another server; Reduce Motion; the app sent to the background during a drag; a last group on a read-only server in view.
- [ ] The accessibility tree of the chips, the sidebar and Arrange Libraries.

### Task 5: O990, one more look

No app code; a repair would be a pull request of its own. With a debugger on the iPad simulator, read which view keeps the room beside the sidebar button after the window goes from narrow to Full Screen Apps, and whether a public call clears it. The steps are in O990's row of `docs/status.md`.

- [ ] Report the view, its frames or insets before and after, what was tried, and either a repair to propose or the text O990's row should gain.
