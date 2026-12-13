# Taiyaku iOS App Icon Design

**Date:** 2026-12-13
**Status:** Approved

## Intent

Give the Taiyaku iOS/iPadOS app a dedicated Home Screen icon (`AppIcon.appiconset`) that carries forward the web wordmark's vertical vermilion `対訳` seal into a square iOS squircle composition without stretching the rectangular seal or losing legibility at small Home Screen sizes.

## Approaches Explored

1. **Round 1 — Square Compositions:**
   - **A (Bookplate):** Narrow vertical `18:33.4` vermilion seal centered on warm Paper with a subtle inset hairline.
   - **B (Daisen Book Cover):** Japanese RTL book spine on the right with the vermilion seal tucked upper-left as a title slip.
   - **C (Parallel Spread):** 50/50 Paper and Ink split ground joined down the center by the tall vermilion seal.
   - **D (Full-Bleed Vermilion Stamp):** Entire squircle filled with vermilion and an inner ivory frame around enlarged vertical `対訳`.
2. **Round 2 — Stylized Hanko Treatments (building on D):**
   - **D1 (Carved Hakubun):** Full-bleed vermilion relief stamp with chiseled ivory frame.
   - **D2 (Stamped Shubun):** Chunky hand-carved vermilion seal stamped onto warm *washi* paper (`#f3eee3`), vertical `対訳`.
   - **D3 (Shuhaku-in):** Half-white, half-red two-tone parallel seal.
   - **D4 (Two-Column Rakkan):** Traditional right-to-left square artist seal (`対` right, `訳` left).
3. **Round 3 — Edge Finish on D2:**
   - Crisp Modern Vector vs. **Subtle Carved** (chosen) vs. Rich Hand-Pressed.

## Chosen Design — D2 Stamped Shubun (Subtle Carved)

- **Composition:** Square hand-carved *shubun* frame (`stroke-width: 5.2` on a `100×100` canvas, `rx="8"`) surrounding vertically stacked Shippori Mincho B1 Bold `対訳` glyphs copied verbatim from `web/public/favicon.svg`. Gentle SVG `feTurbulence` + `feDisplacementMap` (`scale="1.4"`) and subtle carved dry-ink flecks (four along the frame and two on the kanji strokes) give tactile stamp character while remaining sharp at 29–60px icon sizes.
- **Appearances (iOS 17+ universal 1024×1024 opaque 24-bit RGB PNGs):**
  - **Light (default):** Warm *washi* paper gradient (`#f7f2e8` → `#ece5d6`) with cinnabar vermilion stamp ink (`#bf3c21` → `#b0361d` → `#9b2c15`).
  - **Dark (iOS 18+):** Deep Ink gradient (`#1c1914` → `#12100c`) with Taiyaku Ink accent coral (`#ff9d88`).
  - **Tinted (iOS 18+):** Neutral dark monochrome ground (`#222222` → `#0e0e0e`) with light monochrome stamp (`#f0f0f0`) for clean system tinting.
- **Asset & Build Wiring (Zero Binary Images in Git):**
  - Four curated icon styles live as plain-text SVG sources under `clients/ios/Resources/AppIcon/{shubun,hakubun,shuhaku,bookplate}/{light,dark,tinted}.svg` (tracked via `.gitignore` `!` lines). Each style exposes three Home Screen icon sets (**Auto**, **Light**, and **Dark** — 12 total `.appiconset` bundles):
    1. **Stamped Shubun** (`AppIcon` Auto default, `AppIconShubunLight`, `AppIconShubunDark`) — D2 Subtle Carved vermilion hanko on warm paper / deep Ink & coral.
    2. **Carved Hakubun** (`AppIconHakubun`, `AppIconHakubunLight`, `AppIconHakubunDark`) — D1 full-bleed vermilion relief stamp / deep Ink & coral relief stamp.
    3. **Shuhaku-in** (`AppIconShuhaku`, `AppIconShuhakuLight`, `AppIconShuhakuDark`) — D3 two-tone parallel translation seal.
    4. **Bookplate** (`AppIconBookplate`, `AppIconBookplateLight`, `AppIconBookplateDark`) — Option A faithful narrow vertical wordmark seal on paper / ink.
  - `clients/ios/scripts/render-app-icon.sh` deterministically rasterizes all 12 icon sets at 1024×1024 (`.appiconset`) and 192×192 (`AppIconPreview-*.imageset`) via the repo's `@resvg/resvg-js` or `rsvg-convert`, stripping alpha channels into strictly opaque 24-bit RGB PNGs via `magick` or macOS `CoreGraphics`/`ImageIO`.
  - `clients/ios/project.yml` runs `./scripts/render-app-icon.sh` in `options.preGenCommand` and sets `ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon` and `ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS: "YES"`. All rendered PNGs remain gitignored.
- **In-App Switcher:**
  - `SettingsView` adds an **Appearance → App Icon** row (`AppIconPickerView` + `AppIconPickerModel` in `AppUI`) presenting each style with side-by-side **Auto / Light / Dark** squircle preview tiles and calling `UIApplication.shared.setAlternateIconName(_:)`.
