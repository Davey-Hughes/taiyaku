# Web `/` Search Hotkey and Floating Search Bar Design

Date: 2026-12-19
Status: Approved (revised after local testing)
Location: `web/` and `docs/guide/reading.md` (zero Rust server or `clients/ios/` changes)

---

## Intent and Why

On the library screen, the search field sits at the top of the page. When a reader has scrolled down through a long library grid—or is browsing another screen such as a series page—searching requires scrolling back to the top (or navigating back to `/`), losing their place.

Pressing `/` anywhere in the library web UI should focus the search bar immediately without scrolling the page, while keeping it unmistakably the **same** search bar rather than a separate modal search experience. Pressing `Escape` inside the search bar should remove the cursor from it without wiping the query.

## Approaches Considered

1. **One real search bar that floats at the top when scrolled (selected):** Pressing `/` while scrolled down on `/` detaches the actual `#library-search` `<SearchBar>` into a fixed floating bar at the top of `<main>` without scrolling. `Escape` or blur returns it inline with scroll untouched; typing updates `?q=` live and shows the real library search results grid right below it (saving pre-search grid scroll and restoring it when the query is cleared). On other browse screens (`/series/:id`, etc.), `/` shows the exact same floating bar and `Enter` navigates to `/?q=…` (preserving `?library=`).
2. **Centered modal palette with separate live results list:** Tried locally and rejected because a separate modal scrim and separate list felt disconnected from the library search bar, giving the wrong impression about whether they were the same search.
3. **Input-only centered modal:** Avoids a second results list, but still separates the floating input visually from the top search bar.

## Behavior and Constraints

- **Trigger (`Shell.tsx` + `searchHotkey.ts`):**
  - Unmodified `/` keydown (`!ctrlKey && !metaKey && !altKey && !isComposing && keyCode !== 229 && !defaultPrevented`), when focus is not in a text control (`controlKind(target) !== 'text'`), no blocking modal (`[aria-modal="true"]`, `dialog[open]`, `[role="alertdialog"]`) or phone drawer is open, and at least one library is searchable (`status.libraries.length > 0`, valid known `?library=` if present).
  - Inactive inside readers (`BookReader` keeps its own `/` in-book search; React's `<Activity mode="hidden">` tears down `Shell`'s listener while a reader is open).
- **On `/` (Library view, `#library-search` mounted):**
  - When not searching (`?q=` empty) and scrolled down, the search bar stays hidden at the top of the page.
  - When `#library-search` is visible inside `<main>` (desktop) or viewport below `barLine()` (phone): pressing `/` focuses `#library-search` with `{ preventScroll: true }`. No floating bar.
  - When scrolled past `#library-search`: pressing `/` sets `data-floating` on `.search-box` so the **same** `<input id="library-search">` floats (`position: fixed`) over the top of `<main>` aligned with its inline horizontal position, and focuses it with `{ preventScroll: true }`. `<main>` / `window` scroll does not move.
  - When `#library-search` is focused or a search is active (`?q=` non-empty) and scrolling down past `.page-head`: `#library-search` automatically floats at the top of `<main>` (without stealing focus if it wasn't focused) so the focused or active search remains visible while scrolling.
  - Pressing `Escape` (not composing / `keyCode !== 229`) inside `#library-search`—whether inline or floating—calls `preventDefault()` (preventing `<input type="search">` from wiping the query) and `blur()` (removing the cursor) without scrolling. Pressing `Escape` while the floating bar is visible (focused or unfocused) hides the floating bar until `/` is pressed again or `.page-head` scrolls back into view.
  - Clicking/focusing outside an empty floating bar or scrolling `.page-head` back into view unfloats `#library-search` without losing focus or scrolling.
  - Typing a query from a scrolled grid saves the grid's scroll position, shows the search results from the top right under the search bar (unfloating seamlessly into `.page-head`), and clearing the query back to empty restores the saved grid scroll position (re-floating `#library-search` if it still holds focus).
- **On other browse screens (`/series/:id`, `/works/:slug`, `/proposals`, `/config/*`, `/account`, `/about`, or Select mode on `/`):**
  - Pressing `/` mounts a matching floating search bar (`FloatingSearchBar.tsx`) using the same `.search-box[data-floating]` styling and position, scoped to `?library=N` when present.
  - `Enter` navigates to `/?q=…` (preserving `?library=N` when scoped) and closes the floating bar; `Escape` or blur closes it without scrolling.
- **Non-goals / Anti-goals:**
  - No backend or API changes; no `clients/ios/` changes.
  - Never scrolls `<main>` or `window` when pressing `/` or `Escape`.
  - No dark modal scrim or separate results list.
