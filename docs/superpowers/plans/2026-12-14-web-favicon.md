# Web Favicon — Square Shubun Stamp Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the narrow vertical coral web favicon with a square, theme-adaptive *shubun* hollow stamp SVG while keeping build-time `favicon.ico` rasterization and text-only repo assets.

**Architecture:** `web/public/favicon.svg` becomes a `100×100` transparent-ground hollow rounded square frame with verbatim Shippori Mincho B1 Bold `対訳` paths, vermilion `#b0361d` presentation attributes as the default, and a `@media (prefers-color-scheme: dark)` CSS override to `#ff9d88`. `web/favicons.ts` continues rasterizing `favicon.svg` into 16/32/48px PNG-in-ICO frames at dev/build time, and `web/index.html` + `web/label.html` mark `/favicon.ico` with `sizes="32x32"` before `/favicon.svg` so modern browsers select the adaptive SVG.

**Tech Stack:** SVG, TypeScript, Vite (`@resvg/resvg-js` plugin in `web/favicons.ts`), Vitest (`node` project), Biome.

**Spec:** `docs/superpowers/specs/2026-12-14-web-favicon-design.md`

## Global Constraints

- Text-only icon assets in git: only `web/public/favicon.svg` is committed; no `.ico` or `.png` files committed.
- Keep existing Shippori Mincho B1 Bold `対訳` `<path d="...">` outlines verbatim from current `web/public/favicon.svg`.
- No runtime JavaScript for favicon switching.
- Light/default color `#b0361d`; dark color `#ff9d88`; transparent background; clean vector (no `feTurbulence` or dry-ink flecks).
- `web/favicons.ts` continues emitting 16×16, 32×32, and 48×48 PNG frames in `favicon.ico`.

## Review Focus

- `@resvg/resvg-js` rasterizing `favicon.svg` with `@media (prefers-color-scheme: dark)` must still output vermilion (`RGB(176, 54, 29)`) and never black or coral — pinned by pixel-color assertion in Task 1.
- Outer corners of rasterized frames must stay fully transparent (`alpha === 0`) and the `stroke-width="7.5"` frame at `x="4" y="4" width="92" height="92"` must not clip outside `[0, 100]` (`4 - 3.75 = 0.25 >= 0`) — pinned by corner-alpha and geometry assertions in Task 1.
- Both Shippori Mincho B1 Bold `対` and `訳` path outlines must remain byte-for-byte identical to the prior `web/public/favicon.svg` — pinned by exact path-data preservation assertion in Task 1.
- Both `web/index.html` and `web/label.html` must declare `/favicon.ico` with `sizes="32x32"` before `/favicon.svg` with `type="image/svg+xml"` (and never `sizes="any"` on `.ico`) so Chromium/Firefox prefer the adaptive SVG without double-fetching — pinned by HTML `<link>` assertions in Task 2.
- Build and dev runs must not leave binary `.ico`/`.png` files untracked or staged in `web/public/` — verified in Task 2 via `git status` and build output check.

---

### Task 1: Adaptive square Shubun `favicon.svg` and ICO rasterization tests

**Files:**
- Modify: `web/favicons.ts` (export existing `faviconIco`)
- Modify: `web/public/favicon.svg`
- Create: `web/tests/favicons.test.ts`

**Interfaces:**
- Consumes: `@resvg/resvg-js` (`Resvg`), existing `<path d="...">` strings from `web/public/favicon.svg`
- Produces: `export function faviconIco(svg: string): Buffer` in `web/favicons.ts`; updated `web/public/favicon.svg`

- [ ] **Step 1: Export `faviconIco` from `web/favicons.ts`**

Add `export` to `function faviconIco(svg: string): Buffer` in `web/favicons.ts` (no behavior change).

- [ ] **Step 2: Write failing tests in `web/tests/favicons.test.ts`**

Follow `web/tests/theme.test.ts` conventions (`vitest` imports + Vite `?raw` import of `../public/favicon.svg?raw`). Before editing `web/public/favicon.svg`, capture the two verbatim `d="..."` path strings from the existing `web/public/favicon.svg` (or compare against `clients/ios/Resources/AppIcon/shubun/light.svg` `?raw` so the test never duplicates 4KB of path data). Test cases:

```ts
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { Resvg } from '@resvg/resvg-js'
import { describe, expect, it } from 'vitest'
import { faviconIco } from '../favicons'
import faviconSvg from '../public/favicon.svg?raw'

const shubunLightSvg = readFileSync(
  resolve(import.meta.dirname, '../../clients/ios/Resources/AppIcon/shubun/light.svg'),
  'utf8',
)

describe('favicon.svg', () => {
  it('uses a 100x100 transparent square Shubun hollow stamp with dark-mode CSS', () => {
    expect(faviconSvg).toContain('viewBox="0 0 100 100"')
    expect(faviconSvg).toMatch(
      /<rect[^>]*x="4"[^>]*y="4"[^>]*width="92"[^>]*height="92"[^>]*rx="10"[^>]*fill="none"[^>]*stroke="#b0361d"[^>]*stroke-width="7\.5"/,
    )
    expect(faviconSvg).toContain('fill="#b0361d"')
    expect(faviconSvg).toMatch(/@media\s*\(prefers-color-scheme:\s*dark\)/)
    expect(faviconSvg).toContain('#ff9d88')
    expect(faviconSvg).not.toContain('feTurbulence')
  })

  it('preserves the Shippori Mincho B1 Bold glyph paths verbatim', () => {
    const extractPaths = (svg: string) =>
      Array.from(svg.matchAll(/<path\b[^>]*\bd="([^"]+)"/g), (m) => m[1])
    expect(extractPaths(faviconSvg)).toEqual(extractPaths(shubunLightSvg))
  })

  it('rasterizes to a 3-frame vermilion ICO with transparent corners', () => {
    const ico = faviconIco(faviconSvg)
    expect(ico.readUInt16LE(0)).toBe(0)
    expect(ico.readUInt16LE(2)).toBe(1)
    expect(ico.readUInt16LE(4)).toBe(3)
    const sizes = [0, 1, 2].map((i) => ico.readUInt8(6 + i * 16))
    expect(sizes).toEqual([16, 32, 48])
    for (let i = 0; i < 3; i++) {
      const offset = ico.readUInt32LE(6 + i * 16 + 12)
      expect(ico.subarray(offset, offset + 4).toString('hex')).toBe('89504e47')
    }

    const rendered = new Resvg(faviconSvg, { fitTo: { mode: 'width', value: 32 } }).render()
    const { pixels, width } = rendered
    // Corner pixel (0, 0) must be fully transparent (no background tile)
    expect(pixels[3]).toBe(0)
    // Non-transparent pixels must include exact vermilion #b0361d (176, 54, 29) and zero coral #ff9d88 (255, 157, 136)
    let exactVermilion = 0
    let exactCoral = 0
    for (let i = 0; i < pixels.length; i += 4) {
      if (pixels[i + 3] === 255) {
        if (pixels[i] === 176 && pixels[i + 1] === 54 && pixels[i + 2] === 29) exactVermilion++
        if (pixels[i] === 255 && pixels[i + 1] === 157 && pixels[i + 2] === 136) exactCoral++
      }
    }
    expect(width).toBe(32)
    expect(exactVermilion).toBeGreaterThan(50)
    expect(exactCoral).toBe(0)
  })
})
```

- [ ] **Step 3: Run test to verify it fails**

Run: `pnpm -C web test -- tests/favicons.test.ts`
Expected: FAIL on `uses a 100x100 transparent square Shubun hollow stamp` (current `favicon.svg` is `viewBox="0 0 33.4 33.4"` with `#ff9d88` fill).

- [ ] **Step 4: Update `web/public/favicon.svg`**

Replace `web/public/favicon.svg` with the Option B Shubun Stamp SVG preserving both verbatim `対` and `訳` `<path d="...">` strings from the existing file:
- Root: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">`
- Inline `<style>`: `@media (prefers-color-scheme: dark) { .frame { stroke: #ff9d88; } .glyph { fill: #ff9d88; } }`
- Frame: `<rect class="frame" x="4" y="4" width="92" height="92" rx="10" fill="none" stroke="#b0361d" stroke-width="7.5" />`
- Glyphs wrapper: `<g class="glyph" fill="#b0361d">` containing:
  - `対` `<path transform="translate(29.55 44.98) scale(.0405 -.0405)" d="..." />`
  - `訳` `<path transform="translate(29.43 85.66) scale(.0405 -.0405)" d="..." />`

- [ ] **Step 5: Run tests, lint, and typecheck**

Run: `pnpm -C web test -- tests/favicons.test.ts && pnpm -C web lint && pnpm -C web typecheck`
Expected: PASS (3 tests passing, 0 lint or type errors).

- [ ] **Step 6: Commit Task 1**

```bash
git add web/favicons.ts web/public/favicon.svg web/tests/favicons.test.ts
git commit -m "Update web favicon to adaptive square Shubun stamp"
```

---

### Task 2: Update HTML `<link rel="icon">` priority and verify full build

**Files:**
- Modify: `web/index.html:6-7`
- Modify: `web/label.html:6-7`
- Modify: `web/tests/favicons.test.ts`

**Interfaces:**
- Consumes: `web/index.html?raw`, `web/label.html?raw`
- Produces: `<link rel="icon" href="/favicon.ico" sizes="32x32" />` followed by `<link rel="icon" href="/favicon.svg" type="image/svg+xml" />` in both HTML entry points

- [ ] **Step 1: Add failing HTML `<link>` tests to `web/tests/favicons.test.ts`**

Import `indexHtml from '../index.html?raw'` and `labelHtml from '../label.html?raw'` and add a `describe('favicon HTML links', ...)` block checking both files:
- Contains `<link rel="icon" href="/favicon.ico" sizes="32x32" />`
- Contains `<link rel="icon" href="/favicon.svg" type="image/svg+xml" />`
- Index of `/favicon.ico` link is less than index of `/favicon.svg` link
- Does not contain `sizes="any"` on `/favicon.ico`

- [ ] **Step 2: Run test to verify it fails**

Run: `pnpm -C web test -- tests/favicons.test.ts`
Expected: FAIL (both HTML files currently have `type="image/x-icon"` instead of `sizes="32x32"`).

- [ ] **Step 3: Update `web/index.html` and `web/label.html`**

In both `web/index.html` (line 6) and `web/label.html` (line 6), change:
`<link rel="icon" href="/favicon.ico" type="image/x-icon" />`
to:
`<link rel="icon" href="/favicon.ico" sizes="32x32" />`

Keep line 7 (`<link rel="icon" href="/favicon.svg" type="image/svg+xml" />`) unchanged.

- [ ] **Step 4: Run full web test, lint, typecheck, and build verification**

Run:
```bash
pnpm -C web test && pnpm -C web lint && pnpm -C web typecheck && pnpm -C web build
```
Verify:
- All tests pass (`web/tests/favicons.test.ts` and `web/tests/theme.test.ts` and rest of suite).
- `web/dist/favicon.ico` and `web/dist/favicon.svg` both exist after build.
- `git status --short` shows only text files (no `.ico` or `.png` files tracked or untracked in `web/public/`).

- [ ] **Step 5: Commit Task 2**

```bash
git add web/index.html web/label.html web/tests/favicons.test.ts
git commit -m "Prefer SVG favicon over ICO fallback in web HTML entry points"
```
