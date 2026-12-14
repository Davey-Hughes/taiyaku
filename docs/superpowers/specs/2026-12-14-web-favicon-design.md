# Web Favicon — Square Shubun Stamp Design

## Intent

Replace the narrow vertical coral web favicon (`18:33.4`) with a square hollow-frame *shubun* stamp aligned with the default iOS app icon (`clients/ios/Resources/AppIcon/shubun/`), so the favicon fills browser tabs cleanly at 16px and 32px.

## Goals, Non-Goals, and Anti-Goals

- **Goals:** Match the square form factor and *shubun* aesthetic of the default iOS icon; stay legible at 16px and 32px in both light and dark browser tabs; keep all committed icon assets text-only (SVG).
- **Non-goals:** Changing the iOS app icons, adding an `apple-touch-icon` or web app manifest, or adding client-side JavaScript favicon swapping.
- **Anti-goals:** Committing binary image files (`.ico`, `.png`) to git; shrinking the glyphs inside an outer paper tile at 16px; breaking build-time `favicon.ico` generation in `web/favicons.ts`.

## Constraints

- **Text-only repo assets:** Only `web/public/favicon.svg` is committed; `favicon.ico` continues to be rasterized at build/dev time by `web/favicons.ts` (`@resvg/resvg-js` at 16, 32, and 48px).
- **Glyph fidelity:** Keep the existing Shippori Mincho B1 Bold `対訳` path outlines verbatim.
- **No runtime JS:** Theme adaptation happens declaratively inside the SVG.

## Approaches Considered

1. **Adaptive SVG + vermilion `.ico` fallback (Picked):** `web/public/favicon.svg` uses `#b0361d` presentation attributes as the default (light) color and overrides them to `#ff9d88` inside `@media (prefers-color-scheme: dark)`. Chrome, Firefox, and Edge switch automatically with the OS/browser theme; Safari and `.ico` consumers fall back to static vermilion `#b0361d` (rasterized cleanly by `@resvg/resvg-js`). Tradeoff: Safari dark tabs show vermilion instead of coral, in exchange for zero runtime JS and exact Taiyaku light/dark palette tokens everywhere else.
2. **Single universal mid-tone vermilion:** One fixed color (e.g. `#d4462a`) with no media query so Chrome, Firefox, and Safari render identically on light and dark tabs. Rejected because it gives up exact light (`#b0361d`) and dark (`#ff9d88`) token matching on browsers that support adaptive SVG favicons.

## Visual & Technical Decisions

- **Form factor (Option B — Shubun Stamp):** Full `0 0 100 100` square canvas with a transparent background (no outer paper/ink tile), a rounded hollow square frame (`x="4" y="4" width="92" height="92" rx="10" stroke-width="7.5"`), and vertically stacked `対訳` glyphs scaled to `.0405` (~19% larger than the tiled iOS proportion) in clean vector (no `feTurbulence` / dry-ink flecks).
- **Theme adaptation:** Base presentation attributes `stroke="#b0361d"` on the frame and `fill="#b0361d"` on the glyphs; inline `<style>` switches `.frame { stroke: #ff9d88; }` and `.glyph { fill: #ff9d88; }` under `@media (prefers-color-scheme: dark)`. Presentation attributes ensure `@resvg/resvg-js` rasterizes `#b0361d` for `favicon.ico` without relying on CSS fallback behavior.
- **HTML `<link>` priority:** Update `web/index.html` and `web/label.html` to declare `<link rel="icon" href="/favicon.ico" sizes="32x32" />` before `<link rel="icon" href="/favicon.svg" type="image/svg+xml" />` so Chromium/Firefox prefer the adaptive SVG without double-fetching `.ico`, while Safari/legacy consumers keep the raster `.ico` fallback.

## Left to the Builder

- Exact `<g>`/`<path>` transform centering in `web/public/favicon.svg` (matching the validated Option B mockup proportions).
- Adding a lightweight unit test verifying `web/favicons.ts` rasterizes the updated `favicon.svg` into a valid multi-frame ICO (16/32/48px) with vermilion output and no errors.
- Branching/worktree setup from latest `origin/main` before committing and opening a PR if desired.
