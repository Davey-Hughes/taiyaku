import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'
import {
  SIDEBAR_HEADING,
  editionCount,
  volumeCount,
} from '../src/browseTerminology'
import { coverSources } from '../src/library'
import { connectUri } from '../src/qr'
import { volumeWords } from '../src/readerTitle'
import sidebarSource from '../src/Sidebar.tsx?raw'
import libraryCssSource from '../src/styles/library.css?raw'
import tokensCssSource from '../src/styles/tokens.css?raw'

type Rgb = readonly [number, number, number]

interface BrowseTerminologyContract {
  sidebarHeading: string
  seriesVolumeCounts: Array<{ count: number; expected: string }>
  bookEditionCounts: Array<{ count: number; expected: string }>
  volumeNumbers: Array<{ volume: number; end: number | null; expected: string }>
}

interface ReaderPaletteContract {
  ink: Rgb
  text: Rgb
  muted: Rgb
  line: Rgb
  readerAccent: Rgb
}

interface CoverGeometryContract {
  aspectRatio: { numerator: number; denominator: number }
  longEdges: number[]
}

interface ConnectPayloadContract {
  valid: Array<{
    origin: string
    key: string
    expectedURI: string
    expectedNormalizedURL: string
  }>
  invalid: Array<{ raw: string }>
}

function loadContract<T>(name: string): T {
  const path = fileURLToPath(
    new URL(`../../docs/contracts/${name}.json`, import.meta.url),
  )
  return JSON.parse(readFileSync(path, 'utf8')) as T
}

function parseHexRgb(hex: string): Rgb {
  const n = Number.parseInt(hex.slice(1), 16)
  return [(n >> 16) & 255, (n >> 8) & 255, n & 255]
}

function inkTokenRgb(name: string): Rgb {
  const match = tokensCssSource.match(
    new RegExp(
      `--${name}:\\s*light-dark\\(\\s*#[0-9a-fA-F]{6}\\s*,\\s*(#[0-9a-fA-F]{6})\\s*\\)`,
    ),
  )
  if (!match) {
    throw new Error(`tokens.css is missing light-dark() hex pair for --${name}`)
  }
  return parseHexRgb(match[1])
}

describe('cross-client parity contracts', () => {
  it('matches docs/contracts/browse-terminology.json', () => {
    const contract =
      loadContract<BrowseTerminologyContract>('browse-terminology')
    expect(SIDEBAR_HEADING).toBe(contract.sidebarHeading)
    expect(sidebarSource).toMatch(
      new RegExp(
        `sidebar-heading[\\s\\S]*>\\s*${contract.sidebarHeading}\\s*<`,
      ),
    )

    for (const { count, expected } of contract.seriesVolumeCounts) {
      expect(volumeCount(count)).toBe(expected)
    }
    for (const { count, expected } of contract.bookEditionCounts) {
      expect(editionCount(count)).toBe(expected)
    }
    for (const { volume, end, expected } of contract.volumeNumbers) {
      expect(volumeWords(volume, end)).toBe(expected)
    }
  })

  it('matches docs/contracts/reader-palette.json', () => {
    const contract = loadContract<ReaderPaletteContract>('reader-palette')
    expect(inkTokenRgb('bg')).toEqual(contract.ink)
    expect(inkTokenRgb('text')).toEqual(contract.text)
    expect(inkTokenRgb('muted')).toEqual(contract.muted)
    expect(inkTokenRgb('line')).toEqual(contract.line)
    expect(inkTokenRgb('accent')).toEqual(contract.readerAccent)
  })

  it('matches docs/contracts/cover-geometry.json', () => {
    const contract = loadContract<CoverGeometryContract>('cover-geometry')
    const { src, srcSet } = coverSources('/c')
    expect(src).toBe(`/c?w=${contract.longEdges[0]}`)

    const emittedEdges = [...srcSet.matchAll(/[?&]w=(\d+)\b/g)].map((m) =>
      Number(m[1]),
    )
    expect(emittedEdges).toEqual(contract.longEdges)

    const { numerator, denominator } = contract.aspectRatio
    const expectedDescriptors = contract.longEdges.map(
      (edge) => `/c?w=${edge} ${Math.round((edge * numerator) / denominator)}w`,
    )
    expect(srcSet).toBe(expectedDescriptors.join(', '))
    expect(libraryCssSource).toContain(
      `aspect-ratio: ${numerator} / ${denominator}`,
    )
  })

  it('matches docs/contracts/connect-payload.json', () => {
    const contract = loadContract<ConnectPayloadContract>('connect-payload')
    expect(contract.valid.length).toBeGreaterThan(0)
    for (const vector of contract.valid) {
      expect(connectUri(vector.origin, vector.key)).toBe(vector.expectedURI)
    }
  })
})
