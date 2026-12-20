# Web `/` Search Hotkey and Floating Search Bar Plan

**Goal:** Pressing `/` anywhere in the library web UI focuses the library search bar without scrolling the page—inline when visible at the top of `/`, detached in place as a floating bar when scrolled down or scrolling while focused/searching, and as an identical floating bar on other browse screens—while `Escape` blurs the field without wiping the query.

**Design spec:** [docs/superpowers/specs/2026-12-19-web-search-hotkey-design.md](../specs/2026-12-19-web-search-hotkey-design.md)

**Scope:** `web/` and `docs/guide/reading.md` only (no Rust or `clients/ios/` changes).

---

## Architecture

1. **Pure rules (`web/src/searchHotkey.ts`):** Hotkey guard (`isSearchHotkey`, including Safari's post-composition `keyCode === 229`), `isEscapeBlur`, `hasBlockingModal`, viewport/dock geometry (`isRectInView`, `isSearchBoxVisible`, `floatingSearchTop`, `isHeadAtDock`, `isHeadPinnedAtTop`), library scoping (`searchScopeOf`), and URL builder (`librarySearchUrl`).
2. **Shell state & context (`web/src/shell.ts`, `web/src/Shell.tsx`):**
   - `FloatingSearchContext` exposes `floating`, `pinned`, `top`, `left`, `width`, `startFloating`, `stopFloating`, `dismissFloating`, and `syncPinned`.
   - `Shell` owns the 4-state machine (`'none' | 'pinned' | 'inline' | 'detached'`), global `/` listener (torn down under readers by `<Activity mode="hidden">`), `Escape` dismissal for unfocused floating bars, desktop dock pinning (`data-pinned`) + `ResizeObserver` slot sync so the first scroll down never bumps on the compositor, scroll tracking (`isHeadAtDock`), and route/library/query/reveal/status/drawer resets.
3. **Inline & detached inputs (`web/src/SearchBar.tsx`, `web/src/FloatingSearchBar.tsx`):**
   - `SearchBar` renders `#library-search`, applies `data-pinned` / `data-floating` and CSS custom properties, blurs on non-composing `Escape` without clearing text, stops floating on outside blur when empty, notifies `Library` via `onQueryEdit`, and re-syncs dock pinning on mount (e.g. exiting Select mode).
   - `FloatingSearchBar` mounts on non-library routes or during Select mode with identical `.search-box[data-floating]` styling, submitting to `/?q=…` (preserving `?library=`).
4. **Scroll preservation (`web/src/Library.tsx`):** Saves pre-search grid scroll in `onQueryEdit`, scrolls results to top on query entry, and restores grid scroll after `useContinueRow` when cleared (re-floating `#library-search` if focused).
5. **Styles (`web/src/styles/library.css`):** `.search-box[data-pinned]` (desktop-only `position: fixed; z-index: 2`, no shadow) and `.search-box[data-floating]` (`z-index: 9`, below `.phone-bar` / `.view-panel` / `.scrim` / drawer, matching inline `--radius-control` with 150 ms `box-shadow` transition disabled under `prefers-reduced-motion`).
6. **Docs (`docs/guide/reading.md`):** Documents `/`, floating search behavior, and `Escape` blur.

---

## Verification

- `node`: `web/tests/searchHotkey.test.ts`, `web/tests/index.css.test.ts`, `web/tests/styles/base.css.test.ts`
- `jsdom`: `web/tests/SearchBar.test.tsx`, `web/tests/FloatingSearchBar.test.tsx`, `web/tests/Shell.test.tsx`
- `browser`: `web/tests/FloatingSearch.browser.test.tsx`, `web/tests/SearchBar.browser.test.tsx`, `web/tests/Shell.browser.test.tsx`
- Full local gate: `scripts/check-all.sh`
