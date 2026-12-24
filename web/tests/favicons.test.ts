import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { Resvg } from '@resvg/resvg-js'
import { describe, expect, it } from 'vitest'
import { faviconIco } from '../favicons'
import indexHtml from '../index.html?raw'
import labelHtml from '../label.html?raw'
import faviconSvg from '../public/favicon.svg?raw'

const shubunLightSvg = readFileSync(
  resolve(
    import.meta.dirname,
    '../../clients/ios/Resources/AppIcon/shubun/light.svg',
  ),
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

    const rendered = new Resvg(faviconSvg, {
      fitTo: { mode: 'width', value: 32 },
    }).render()
    const { pixels, width } = rendered
    // Corner pixel (0, 0) must be fully transparent (no background tile)
    expect(pixels[3]).toBe(0)
    // Non-transparent pixels must include exact vermilion #b0361d (176, 54, 29) and zero coral #ff9d88 (255, 157, 136)
    let exactVermilion = 0
    let exactCoral = 0
    for (let i = 0; i < pixels.length; i += 4) {
      if (pixels[i + 3] === 255) {
        if (pixels[i] === 176 && pixels[i + 1] === 54 && pixels[i + 2] === 29) {
          exactVermilion++
        }
        if (
          pixels[i] === 255 &&
          pixels[i + 1] === 157 &&
          pixels[i + 2] === 136
        ) {
          exactCoral++
        }
      }
    }
    expect(width).toBe(32)
    expect(exactVermilion).toBeGreaterThan(50)
    expect(exactCoral).toBe(0)
    // Drawing the frames is all processor time, which a busy machine makes slow.
  }, 60_000)
})

describe('favicon HTML links', () => {
  const icoLink = '<link rel="icon" href="/favicon.ico" sizes="32x32" />'
  const svgLink = '<link rel="icon" href="/favicon.svg" type="image/svg+xml" />'

  it.each([
    ['index.html', indexHtml],
    ['label.html', labelHtml],
  ])(
    '%s lists 32x32 ICO fallback before SVG icon without sizes="any"',
    (_name, html) => {
      expect(html).toContain(icoLink)
      expect(html).toContain(svgLink)
      expect(html.indexOf(icoLink)).toBeLessThan(html.indexOf(svgLink))
      expect(html).not.toMatch(
        /<link[^>]*href="\/favicon\.ico"[^>]*sizes="any"/,
      )
    },
  )
})
