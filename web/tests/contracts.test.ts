import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { describe, expect, it, vi } from 'vitest'
import type { Edition } from '../src/book'
import { isJapanese } from '../src/bookSearch'
import {
  PAGE_TRANSITION_WORDS,
  PAGE_WORDS,
  PAGES,
  TYPEFACE_CATEGORIES,
  TYPEFACE_CSS,
  TYPEFACE_WORDS,
  TYPEFACES,
  WRITING_WORDS,
} from '../src/bookSettings'
import {
  editionCount,
  SIDEBAR_HEADING,
  volumeCount,
} from '../src/browseTerminology'
import { coverSources } from '../src/library'
import { PAGE_TRANSITIONS } from '../src/modules/bookLayout'
import {
  WRITING_DIRECTIONS,
  type WritingDirection,
  isVertical,
} from '../src/modules/bookText'
import { searchRead } from '../src/pageReads'
import {
  classifyRefusal,
  type RefusalAction,
  type RefusalCase,
} from '../src/positionSaves'
import { connectUri } from '../src/qr'
import { volumeWords } from '../src/readerTitle'
import sidebarSource from '../src/Sidebar.tsx?raw'
import bookCssSource from '../src/styles/book.css?raw'
import libraryCssSource from '../src/styles/library.css?raw'
import readerCssSource from '../src/styles/reader.css?raw'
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
  bookPages: {
    sepia: {
      background: Rgb
      ink: Rgb
    }
  }
}

interface BookJapaneseContract {
  languageTags: Array<{ tag: string | null; expected: boolean | null }>
  textSamples: Array<{ name: string; sample: string; expected: boolean }>
  writingDirections: Array<{ id: WritingDirection; label: string }>
  verticalResolution: Array<{
    direction: string
    isJapanese: boolean
    prefersVertical: boolean
    expected: boolean
  }>
}

interface BookAppearanceContract {
  themes: Array<{
    id: string
    label: string
    isDark: boolean
    background: Rgb
    ink: Rgb
  }>
  iosFonts: Array<{
    id: string
    label: string
    category: string
    cssFontFamily: string | null
  }>
  webFonts: Array<{
    id: string
    label: string
    category: string
    cssFontFamily: string | null
  }>
  pageTransitions: Array<{
    id: string
    label: string
  }>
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

interface PositionSavesContract {
  wire: {
    get: {
      positions: Array<{
        edition: string
        slot: number
        updated: string
        save: string
      }>
    }
    put: {
      edition: string
      slot: number
      save: string
      knew: Record<string, string[]>
    }
    refusedEmpty: {
      positions: unknown[]
    }
  }
  client: Array<RefusalCase & { name: string; action: RefusalAction }>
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

function hexTokenRgb(name: string): Rgb {
  const match = tokensCssSource.match(
    new RegExp(`--${name}:\\s*(#[0-9a-fA-F]{6})\\s*;`),
  )
  if (!match) {
    throw new Error(`tokens.css is missing hex token for --${name}`)
  }
  return parseHexRgb(match[1])
}

function editionWith(language: string | null, text: string): Edition {
  return {
    label: 'test',
    language,
    blocks: [{ text, heading: false, sentences: [[0, text.length]] }],
  }
}

describe('cross-client parity contracts', () => {
  it('sends each library search query intact under its scoped cache key', async ({
    onTestFinished,
  }) => {
    const cases = loadContract<Array<{ query: string }>>('library-search')
    const fetchMock = vi.fn((_url: string) =>
      Promise.resolve(Response.json({ series: [], unfiled: [] })),
    )
    vi.stubGlobal('fetch', fetchMock)
    onTestFinished(() => {
      vi.unstubAllGlobals()
    })
    for (const { query } of cases) {
      const request = searchRead(query, 7)
      await request.fetch(() => true)
      const address = fetchMock.mock.lastCall?.[0]
      expect(address).toBe(request.address)
      const url = new URL(request.address, 'https://example.org')
      expect(url.pathname).toBe('/api/library/search')
      expect([...url.searchParams]).toEqual([
        ['q', query],
        ['library', '7'],
      ])
    }
  })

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
    expect(hexTokenRgb('book-sepia')).toEqual(
      contract.bookPages.sepia.background,
    )
    expect(hexTokenRgb('book-sepia-ink')).toEqual(contract.bookPages.sepia.ink)
  })

  it('matches docs/contracts/book-japanese.json', () => {
    const contract = loadContract<BookJapaneseContract>('book-japanese')
    const japaneseText = '吾輩は猫である。'
    const englishText = 'It was the best of times.'

    for (const { tag, expected } of contract.languageTags) {
      if (expected === true) {
        expect(isJapanese(editionWith(tag, englishText)), String(tag)).toBe(
          true,
        )
      } else if (expected === false) {
        expect(isJapanese(editionWith(tag, japaneseText)), String(tag)).toBe(
          false,
        )
      } else {
        expect(isJapanese(editionWith(tag, japaneseText)), String(tag)).toBe(
          true,
        )
        expect(isJapanese(editionWith(tag, englishText)), String(tag)).toBe(
          false,
        )
      }
    }

    for (const { name, sample, expected } of contract.textSamples) {
      expect(isJapanese(editionWith(null, sample)), name).toBe(expected)
    }

    expect(WRITING_DIRECTIONS).toEqual(
      contract.writingDirections.map((d) => d.id),
    )
    expect(
      Object.entries(WRITING_WORDS).map(([id, label]) => ({ id, label })),
    ).toEqual(contract.writingDirections)

    for (const v of contract.verticalResolution) {
      expect(
        isVertical(
          v.direction,
          v.isJapanese,
          v.prefersVertical ? 'rtl' : 'ltr',
        ),
        JSON.stringify(v),
      ).toBe(v.expected)
    }
  })

  it('matches docs/contracts/book-appearance.json', () => {
    const contract = loadContract<BookAppearanceContract>('book-appearance')

    expect(PAGES).toEqual(contract.themes.map((t) => t.id))
    expect(PAGES.map((id) => ({ id, label: PAGE_WORDS[id] }))).toEqual(
      contract.themes.map(({ id, label }) => ({ id, label })),
    )

    const kebab = (id: string) =>
      id.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`)
    for (const theme of contract.themes) {
      const token = `book-${kebab(theme.id)}`
      expect(hexTokenRgb(token), `${theme.id} background`).toEqual(
        theme.background,
      )
      expect(hexTokenRgb(`${token}-ink`), `${theme.id} ink`).toEqual(theme.ink)
      expect(bookCssSource, `book.css reader ${theme.id}`).toContain(
        `.book-reader[data-page="${theme.id}"]`,
      )
      expect(bookCssSource, `book.css text ${theme.id}`).toContain(
        `.book-text[data-page="${theme.id}"]`,
      )
      expect(bookCssSource, `book.css footnote ${theme.id}`).toContain(
        `.book-footnote[data-page="${theme.id}"]`,
      )
      expect(readerCssSource, `reader.css swatch ${theme.id}`).toContain(
        `.book-settings-swatch[data-page="${theme.id}"]`,
      )
    }

    expect(TYPEFACES).toEqual(contract.webFonts.map((f) => f.id))
    expect(
      TYPEFACES.map((id) => ({
        id,
        label: TYPEFACE_WORDS[id],
        category: TYPEFACE_CATEGORIES[id],
        cssFontFamily: TYPEFACE_CSS[id],
      })),
    ).toEqual(contract.webFonts)

    expect(PAGE_TRANSITIONS).toEqual(contract.pageTransitions.map((t) => t.id))
    expect(
      PAGE_TRANSITIONS.map((id) => ({ id, label: PAGE_TRANSITION_WORDS[id] })),
    ).toEqual(contract.pageTransitions)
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

  it('matches docs/contracts/position-saves.json', () => {
    const contract = loadContract<PositionSavesContract>('position-saves')
    expect(contract.wire.get.positions.length).toBeGreaterThan(0)
    for (const position of contract.wire.get.positions) {
      expect(typeof position.edition).toBe('string')
      expect(typeof position.slot).toBe('number')
      expect(typeof position.updated).toBe('string')
      expect(position.save).toMatch(/^[A-Za-z0-9_-]{1,64}$/)
    }
    expect(typeof contract.wire.put.edition).toBe('string')
    expect(typeof contract.wire.put.slot).toBe('number')
    expect(contract.wire.put.save).toMatch(/^[A-Za-z0-9_-]{1,64}$/)
    expect(Object.keys(contract.wire.put.knew).length).toBeGreaterThan(0)
    expect(contract.wire.refusedEmpty).toEqual({ positions: [] })

    expect(contract.client.length).toBeGreaterThan(0)
    for (const vector of contract.client) {
      expect(typeof vector.name).toBe('string')
      expect(Array.isArray(vector.answer), vector.name).toBe(true)
      for (const pos of vector.answer) {
        expect(typeof pos.edition, vector.name).toBe('string')
        expect(typeof pos.save, vector.name).toBe('string')
        expect(typeof pos.finished, vector.name).toBe('boolean')
        expect(typeof pos.onScreen, vector.name).toBe('boolean')
      }
      expect(typeof vector.save.edition, vector.name).toBe('string')
      expect(typeof vector.save.id, vector.name).toBe('string')
      expect(
        typeof vector.save.knew === 'object' &&
          vector.save.knew !== null &&
          !Array.isArray(vector.save.knew),
        vector.name,
      ).toBe(true)
      expect(Array.isArray(vector.laterOwn), vector.name).toBe(true)
      expect(
        typeof vector.unconfirmedOwn === 'object' &&
          vector.unconfirmedOwn !== null &&
          !Array.isArray(vector.unconfirmedOwn),
        vector.name,
      ).toBe(true)
      expect(typeof vector.openReader, vector.name).toBe('boolean')
      expect(typeof vector.isNewest, vector.name).toBe('boolean')
      expect(typeof vector.action.kind, vector.name).toBe('string')
      if (
        vector.action.kind === 'acceptOnScreen' ||
        vector.action.kind === 'offer'
      ) {
        expect(typeof vector.action.edition, vector.name).toBe('string')
        expect(typeof vector.action.save, vector.name).toBe('string')
      } else if (vector.action.kind === 'resend') {
        expect(Array.isArray(vector.action.dropEditions), vector.name).toBe(
          true,
        )
      }

      const { name, action, ...input } = vector
      expect(classifyRefusal(input), name).toEqual(action)
    }
  })
})
