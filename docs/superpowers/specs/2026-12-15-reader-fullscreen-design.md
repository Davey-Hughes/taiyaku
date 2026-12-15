# Web Reader Fullscreen Toggle Design

## Intent

Add a fullscreen control and keyboard shortcut (`f`) using the browser `Fullscreen API` to both the web page reader and the web book reader, so desktop reading fills the display without browser chrome. Closes the deferred "Fullscreen mode in the reader" note in `docs/status.md`.

## Goals, Non-Goals, and Anti-Goals

- **Goals:** Enter and exit browser fullscreen from `TopBar` and with `f` in both readers; move the book reader's Two pages shortcut (`TWO_PAGES_KEY`) from `f` to `F`; keep button state (`aria-pressed`, label, title, icon) synced with `fullscreenchange` (including browser-driven exits like `Escape`); hide the control and Help row when the browser lacks `Fullscreen API` support; exit fullscreen automatically when leaving or unmounting a reader.
- **Non-goals:** Persisting fullscreen across visits (browsers require a user gesture to enter fullscreen), changing iOS/native fullscreen behavior, or using the Chromium-only Keyboard Lock API to override `Escape`.
- **Anti-goals:** Rendering a dead button on browsers without `Fullscreen API` (e.g. iPhone Safari); stranding the browse UI in fullscreen after leaving a reader; leaving the reader on `Escape` if a browser delivers the keydown while still fullscreen; leaking unhandled promise rejections when a browser refuses a fullscreen transition.

## Constraints

- **Target element:** Request fullscreen on `document.documentElement` so `data-theme` tokens (`web/src/theme.ts`), modal `<dialog>` elements (`BookReader.tsx`, `BookFootnote.tsx`), and fixed overlays keep working inside fullscreen.
- **Browser compatibility:** Support standard `Fullscreen API` properties/methods/events (`fullscreenEnabled`, `fullscreenElement`, `requestFullscreen`, `exitFullscreen`, `fullscreenchange`) with Safari's `webkit*` prefixed fallbacks.
- **Settings panel neutrality:** Keep `modules/fullscreen.ts` at `defaults: {}` so `Settings.tsx` generates no empty section.
- **Top bar layout:** Use `.reader-icon-button` beside Settings (`s`) in `TopBar.tsx` so compact viewports keep their existing sizing and spacing.

## Approaches Considered

1. **`modules/fullscreen.ts` reader module + shared `fullscreen.ts` helper/hook (Picked):** Follows `modules/settings.ts` (`defaults: {}`, `TOGGLE_KEY = 'f'`, `TOGGLE_INTENT = 'fullscreen:toggle'`), registered in both `modules/registry.ts` and `BookReader.tsx`. Single declaration of the key and label, automatic `buildRegistry` collision check, and `TopBar.tsx` imports `TOGGLE_KEY` the same way it imports `SETTINGS_KEY` and `READ_KEY`. Trade-off: appears as its own one-row **Fullscreen** group in Help (matching Settings and Read aloud).
2. **Built-in key in `READER_KEYS` and `BOOK_KEYS` + shared `fullscreen.ts` helper/hook:** Lists `f` under **Reading** in Help instead of a separate group. Rejected because it duplicates the binding across `keys.ts` and `book.ts`, widens `Intent` and `KeyAction`, and bypasses `buildRegistry`'s collision check.

## Decisions

- **Shortcuts:** `f` toggles fullscreen in both readers; book reader `TWO_PAGES_KEY` moves from `f` to `F` (`web/src/modules/bookLayout.ts`).
- **Fullscreen state & hook (`web/src/fullscreen.ts`):** Pure helpers (`canFullscreen`, `isFullscreen`, `toggleFullscreen`, `exitFullscreen`) that safely handle prefixed Safari APIs and swallow rejected promises, plus `useFullscreen()` returning `{ supported, active, toggle }`, subscribing to `fullscreenchange` / `webkitfullscreenchange`, and calling `exitFullscreen()` on unmount when active.
- **TopBar control (`web/src/TopBar.tsx`, threaded through `web/src/Chrome.tsx`):** Optional `fullscreen?: { active: boolean; onToggle: () => void }` prop, passed only when `supported` is true so unsupported browsers draw no button. Placed before Settings with `className="reader-icon-button"`, `aria-pressed={fullscreen.active}`, visually hidden label and hover `title` (`Enter fullscreen (f)` / `Exit fullscreen (f)`), and enter/exit corner-bracket SVG icons.
- **Keyboard & Help gating:** When unsupported, omit `fullscreenModule` from Help's rendered module list in both readers and leave `f` unhandled so Help never advertises an unavailable shortcut. If `Escape` arrives while `isFullscreen()` is still true, exit fullscreen rather than closing panels or leaving the reader.

## Left to the Builder

- Exact 24×24 SVG paths for the enter/exit fullscreen icons matching `TopBar.tsx`'s stroke style.
- Unit (`node`), component (`jsdom`), and browser (`playwright`) tests covering `fullscreen.ts`, `modules/fullscreen.ts`, `keyplan.ts`, `TopBar.tsx`, `App.tsx`, `BookReader.tsx`, and the `TWO_PAGES_KEY` change (`f` → `F`), with hand-mutation verification per `AGENTS.md`.
- Updating `docs/status.md` (marking the fullscreen note shipped and updating test counts).
- Creating a clean feature worktree/branch from `origin/main` before committing (leaving unrelated local `clients/ios/` changes on `main` untouched).
