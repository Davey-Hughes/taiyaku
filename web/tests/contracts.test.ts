import { describe, expect, it, vi } from 'vitest'
import {
  type Book,
  counterpart,
  type Edition,
  rows,
  sentenceMap,
  sentenceSpan,
  setUnder,
  span,
} from '../src/book'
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
  continueCaption,
  editionCount,
  issueCaption,
  placeWords,
  SIDEBAR_HEADING,
  seriesCaption,
  volumeCount,
} from '../src/browseTerminology'
import configSource from '../src/Config.tsx?raw'
import { TABS } from '../src/config'
import documentStartSource from '../src/documentStart.ts?raw'
import { BOOK_READER_PATH, COMIC_READER_PATH } from '../src/keptPage'
import {
  coverSources,
  type SearchHitRef,
  searchTilesOf,
  type SeriesCard,
  type WorkCard,
} from '../src/library'
import { PAGE_TRANSITIONS } from '../src/modules/bookLayout'
import {
  WRITING_DIRECTIONS,
  type WritingDirection,
  isVertical,
} from '../src/modules/bookText'
import {
  BLANK_DEVIATION,
  GRAY_HEIGHT,
  LANDSCAPE_ASPECT,
  MATCH_SCORE,
  measurePair,
} from '../src/pageMatch/matcher'
import { searchRead } from '../src/pageReads'
import {
  classifyRefusal,
  type RefusalAction,
  type RefusalCase,
} from '../src/positionSaves'
import { connectUri } from '../src/qr'
import { volumeWords } from '../src/readerTitle'
import routeChunksSource from '../src/routeChunks.ts?raw'
import routesSource from '../src/Routes.tsx?raw'
import sidebarSource from '../src/Sidebar.tsx?raw'
import bookCssSource from '../src/styles/book.css?raw'
import libraryCssSource from '../src/styles/library.css?raw'
import readerCssSource from '../src/styles/reader.css?raw'
import tokensCssSource from '../src/styles/tokens.css?raw'
import routeStabilitySource from './routeStability.browser.test.tsx?raw'
import { loadContract } from './support/contracts'
import { type Scene, type ScenePage, sceneGray } from './support/pageScenes'

type Rgb = readonly [number, number, number]

interface PageMatchContract {
  matchScore: number
  blankDeviation: number
  landscapeAspect: number
  grayHeight: number
  tolerance: { s: number; dx: number; dy: number }
  scenes: Record<string, Scene>
  cases: Array<{
    name: string
    a: ScenePage
    b: ScenePage
    expect:
      | { kind: 'matched'; s: number; dx: number; dy: number }
      | { kind: 'weak' | 'blank' | 'landscape' }
  }>
}

interface BrowseTerminologyContract {
  sidebarHeading: string
  seriesVolumeCounts: Array<{ count: number; expected: string }>
  bookEditionCounts: Array<{ count: number; expected: string }>
  volumeNumbers: Array<{ volume: number; end: number | null; expected: string }>
  placeWords: Array<{
    book: boolean
    percent?: number
    page?: number
    upNext?: boolean
    expected: string | null
  }>
  continueCaptions: Array<{
    volume: number | null
    end?: number | null
    words: string | null
    expected: string
  }>
  issueCaptions: Array<{
    tag: string | null
    words: string | null
    expected: string
  }>
  seriesReadCounts: Array<{
    count: number
    finished: number
    showRead?: boolean
    expected: string
  }>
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

interface BookAlignmentLayoutContract {
  book: Book
  blockSpans: Array<{
    from: string
    to: string
    block: number
    expected: [number, number]
  }>
  counterparts: Array<{
    from: string
    to: string
    block: number
    expected: number
  }>
  alignedRows: Array<{
    primary: string
    companion: string
    expected: Array<[number, number, number, number]>
  }>
  sentenceMaps: Array<{
    from: string
    to: string
    expected: Array<[number, number]>
  }>
  sentenceSpans: Array<{
    from: string
    to: string
    sentence: number
    expected: [number, number]
  }>
  interlinearGroups: Array<{
    from: string
    to: string
    expected: Array<[number, number] | null>
  }>
}

interface CoverGeometryContract {
  aspectRatio: { numerator: number; denominator: number }
  longEdges: number[]
  readLine: { height: number; edge: number; minFill: number; trackMix: number }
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
    getClearedEmpty: {
      positions: unknown[]
      cleared: string
    }
    put: {
      edition: string
      slot: number
      save: string
      knew: Record<string, string[]>
    }
    putWithClear: {
      edition: string
      slot: number
      save: string
      knew: Record<string, string[]>
      knew_clear: string
    }
    putNullClear: {
      edition: string
      slot: number
      save: string
      knew: Record<string, string[]>
      knew_clear: null
    }
    refusedEmpty: {
      positions: unknown[]
    }
  }
  client: Array<RefusalCase & { name: string; action: RefusalAction }>
}

interface DocumentRoutesContract {
  version: number
  ssr: Array<{
    id: string
    page: string
    path: string
    entry: string
    adminOnly: boolean
    titleFonts: boolean
    reads: string[]
  }>
  clientOnly: Array<{
    path: string
    reason: string
  }>
}

const VALID_SSR_ENTRIES = new Set([
  'index.html',
  'src/Proposals.tsx',
  'src/Account.tsx',
  'src/About.tsx',
  'src/Config.tsx',
])

function declaredRoutePaths(): string[] {
  const pageRoutesBlock = /const PAGE_ROUTES\s*=\s*\(([\s\S]*?)\n\)/.exec(
    routesSource,
  )?.[1]
  expect(pageRoutesBlock).toBeDefined()

  const readerRoutesBlock = /const READER_ROUTES\s*=\s*\(([\s\S]*?)\n\)/.exec(
    routesSource,
  )?.[1]
  expect(readerRoutesBlock).toBeDefined()

  const configRoutesBlock = /<Routes>([\s\S]*?)<\/Routes>/.exec(
    configSource,
  )?.[1]
  expect(configRoutesBlock).toBeDefined()

  const routes = new Set<string>()
  for (const [, rawPath] of (pageRoutesBlock ?? '').matchAll(
    /<Route\b[^>]*\bpath="([^"]+)"/g,
  )) {
    if (rawPath === '*') continue
    if (rawPath === '/config/*') {
      expect(configRoutesBlock).toMatch(/<Route\b[^>]*\bindex\b/)
      routes.add('/config')
      for (const tab of TABS) {
        routes.add(`/config/${tab.path}`)
        if (tab.pages) routes.add(`/config/${tab.path}/*`)
        if (tab.make !== undefined) routes.add(`/config/${tab.make}`)
      }
      for (const [, subPath] of (configRoutesBlock ?? '').matchAll(
        /<Route\b[^>]*\bpath="([^"]+)"/g,
      )) {
        if (subPath !== '*') routes.add(`/config/${subPath}`)
      }
      continue
    }
    routes.add(rawPath)
  }

  const readerConstants: Record<string, string> = {
    COMIC_READER_PATH,
    BOOK_READER_PATH,
  }
  for (const [, literalPath, constantName] of (
    readerRoutesBlock ?? ''
  ).matchAll(/<Route\b[^>]*\bpath=(?:"([^"]+)"|\{([A-Z_]+)\})/g)) {
    if (literalPath !== undefined) {
      routes.add(literalPath)
    } else if (constantName !== undefined) {
      const resolved = readerConstants[constantName]
      expect(
        resolved,
        `unmapped reader route constant: ${constantName}`,
      ).toBeDefined()
      routes.add(resolved)
    }
  }

  return [...routes]
}

function stabilityShellPaths(): string[] {
  const block =
    /const SHELL_ROUTES\s*:\s*readonly ShellRouteSpec\[\]\s*=\s*\[([\s\S]*?)\n\]/.exec(
      routeStabilitySource,
    )?.[1]
  expect(block).toBeDefined()
  return [...(block ?? '').matchAll(/^\s{4}path:\s*'([^']+)'/gm)].map(
    (m) => m[1],
  )
}

function preloadLoaderByPage(): Map<string, string> {
  const block =
    /export function preloadDocumentRoute\([\s\S]*?\)\s*\{([\s\S]*?)\n\}/.exec(
      routeChunksSource,
    )?.[1]
  expect(block).toBeDefined()
  const handlers = new Map<string, string>()
  let pending: string[] = []
  for (const line of (block ?? '').split('\n')) {
    const caseMatch = /case\s+'([^']+)'\s*:/.exec(line)
    if (caseMatch) {
      pending.push(caseMatch[1])
      continue
    }
    const returnMatch = /return\s+(Lazy[A-Za-z]+)\.load\(\)/.exec(line)
    if (returnMatch) {
      for (const page of pending) handlers.set(page, returnMatch[1])
      pending = []
    }
  }
  return handlers
}

function documentStartFunctionBody(name: string): string {
  const block = new RegExp(
    `export function ${name}\\([\\s\\S]*?\\):[^{]*\\{([\\s\\S]*?)\\n\\}`,
  ).exec(documentStartSource)?.[1]
  expect(block, `missing ${name} body in documentStart.ts`).toBeDefined()
  return block ?? ''
}

function expectedLoaderForEntry(entry: string): string {
  const name = /^src\/([A-Za-z]+)\.tsx$/.exec(entry)?.[1]
  expect(name, `unexpected ssr entry: ${entry}`).toBeDefined()
  return `Lazy${name}`
}

describe('document-routes contract', () => {
  it('has valid schema, unique identifiers, and exact parity with declared app routes', () => {
    const contract = loadContract<DocumentRoutesContract>('document-routes')
    expect(contract.version).toBe(1)
    expect(contract.ssr.length).toBeGreaterThan(0)
    expect(contract.clientOnly.length).toBeGreaterThan(0)

    const ids = new Set<string>()
    const pages = new Set<string>()
    const paths = new Set<string>()

    for (const route of contract.ssr) {
      expect(route.id.length).toBeGreaterThan(0)
      expect(route.page.length).toBeGreaterThan(0)
      expect(route.path.startsWith('/')).toBe(true)
      expect(VALID_SSR_ENTRIES.has(route.entry), route.id).toBe(true)
      expect(typeof route.adminOnly).toBe('boolean')
      expect(typeof route.titleFonts).toBe('boolean')
      expect(Array.isArray(route.reads)).toBe(true)
      expect(route.reads.length).toBeGreaterThan(0)

      expect(ids.has(route.id), `duplicate ssr id: ${route.id}`).toBe(false)
      expect(pages.has(route.page), `duplicate ssr page: ${route.page}`).toBe(
        false,
      )
      expect(paths.has(route.path), `duplicate route path: ${route.path}`).toBe(
        false,
      )
      ids.add(route.id)
      pages.add(route.page)
      paths.add(route.path)
    }

    for (const route of contract.clientOnly) {
      expect(route.path.startsWith('/')).toBe(true)
      expect(route.reason.length).toBeGreaterThan(0)
      expect(paths.has(route.path), `duplicate route path: ${route.path}`).toBe(
        false,
      )
      paths.add(route.path)
    }

    const declared = declaredRoutePaths()
    for (const routePath of declared) {
      expect(
        paths.has(routePath),
        `declared route missing from document-routes.json: ${routePath}`,
      ).toBe(true)
    }
    for (const contractPath of paths) {
      expect(
        declared.includes(contractPath),
        `orphan route in document-routes.json: ${contractPath}`,
      ).toBe(true)
    }
  })

  it('covers every top-level shell route in routeStability.browser.test.tsx', () => {
    const contract = loadContract<DocumentRoutesContract>('document-routes')
    const expectedShell = [
      ...contract.ssr.map((route) =>
        route.path.replace(':id', '1').replace(':slug', 'work-1'),
      ),
      '/about/licence',
    ]
    const covered = stabilityShellPaths()

    for (const routePath of expectedShell) {
      expect(
        covered.includes(routePath),
        `missing shell route in routeStability.browser.test.tsx: ${routePath}`,
      ).toBe(true)
    }
    expect(covered).toHaveLength(expectedShell.length)
  })

  it('wires every ssr page in documentStart.ts and preloadDocumentRoute', () => {
    const contract = loadContract<DocumentRoutesContract>('document-routes')
    const preload = preloadLoaderByPage()
    const isDocumentStartBody = documentStartFunctionBody('isDocumentStart')
    const documentAnswersBody = documentStartFunctionBody('documentAnswers')

    for (const route of contract.ssr) {
      expect(
        documentStartSource,
        `missing page variant in documentStart.ts: ${route.page}`,
      ).toContain(`page: '${route.page}'`)
      expect(
        isDocumentStartBody,
        `missing validation branch in isDocumentStart: ${route.page}`,
      ).toContain(`case '${route.page}':`)
      expect(
        documentAnswersBody,
        `missing answer branch in documentAnswers: ${route.page}`,
      ).toContain(`case '${route.page}':`)

      if (route.entry === 'index.html') {
        expect(
          preload.has(route.page),
          `entry-chunk route should not preload a lazy chunk: ${route.page}`,
        ).toBe(false)
      } else {
        expect(
          preload.get(route.page),
          `preloadDocumentRoute mismatch for ${route.page}`,
        ).toBe(expectedLoaderForEntry(route.entry))
      }
    }
  })
})

interface LibrarySearchRankingContract {
  wireOrder: Array<{
    name: string
    series: Array<{ id: number; title: string }>
    unfiled: Array<{ id: number; slug: string; title: string }>
    order?: SearchHitRef[]
    expected: string[]
  }>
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

describe('book-alignment-layout contract', () => {
  it('matches docs/contracts/book-alignment-layout.json across spans, counterparts, rows, sentences, and interlinear grouping', () => {
    const contract = loadContract<BookAlignmentLayoutContract>(
      'book-alignment-layout',
    )

    for (const vector of contract.blockSpans) {
      expect(
        span(contract.book, vector.from, vector.to, vector.block),
        `span ${vector.from}->${vector.to} block ${vector.block}`,
      ).toEqual(vector.expected)
    }

    for (const vector of contract.counterparts) {
      expect(
        counterpart(contract.book, vector.from, vector.to, vector.block),
        `counterpart ${vector.from}->${vector.to} block ${vector.block}`,
      ).toBe(vector.expected)
    }

    for (const vector of contract.alignedRows) {
      expect(
        rows(contract.book, vector.primary, vector.companion),
        `rows ${vector.primary}/${vector.companion}`,
      ).toEqual(vector.expected)
    }

    for (const vector of contract.sentenceMaps) {
      expect(
        sentenceMap(contract.book, vector.from, vector.to),
        `sentenceMap ${vector.from}->${vector.to}`,
      ).toEqual(vector.expected)
    }

    for (const vector of contract.sentenceSpans) {
      expect(
        sentenceSpan(contract.book, vector.from, vector.to, vector.sentence),
        `sentenceSpan ${vector.from}->${vector.to} sentence ${vector.sentence}`,
      ).toEqual(vector.expected)
    }

    for (const vector of contract.interlinearGroups) {
      const map = sentenceMap(contract.book, vector.from, vector.to)
      const actual = map.map((_, n) => setUnder(map, n) ?? null)
      expect(actual, `interlinearGroups ${vector.from}->${vector.to}`).toEqual(
        vector.expected,
      )
    }
  })
})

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
      const request = searchRead(query, { library: 7 })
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
    for (const {
      book,
      percent,
      page,
      upNext,
      expected,
    } of contract.placeWords) {
      const place =
        percent === undefined || page === undefined
          ? undefined
          : { page, percent }
      expect(placeWords(place, book, upNext ?? false)).toBe(expected)
    }
    for (const { volume, end, words, expected } of contract.continueCaptions) {
      expect(continueCaption(volume, end ?? null, words)).toBe(expected)
    }
    expect(contract.issueCaptions).not.toHaveLength(0)
    for (const { tag, words, expected } of contract.issueCaptions) {
      expect(issueCaption(tag, words)).toBe(expected)
    }
    for (const {
      count,
      finished,
      showRead,
      expected,
    } of contract.seriesReadCounts) {
      expect(seriesCaption(count, finished, showRead ?? true)).toBe(expected)
      if (showRead !== false) {
        expect(seriesCaption(count, finished, false)).toBe(volumeCount(count))
      }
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

    const { height, edge, minFill, trackMix } = contract.readLine
    const track = `color-mix(in srgb, var(--bg) ${trackMix}%, transparent)`
    const line = libraryCssSource.match(/\.read-line \{([^}]*)\}/)?.[1] ?? ''
    expect(line).toContain(`height: ${height}px;`)
    expect(line).toContain(`background: ${track};`)
    expect(line).toContain(`box-shadow: 0 -${edge}px 0 ${track};`)
    const fill = libraryCssSource.match(/\.read-line::before \{([^}]*)\}/)?.[1]
    expect(fill).toContain(`width: max(${minFill}px, var(--read));`)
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
    expect(contract.wire.getClearedEmpty).toEqual({
      positions: [],
      cleared: expect.stringMatching(/^[A-Za-z0-9_-]{1,64}$/),
    })
    expect(typeof contract.wire.put.edition).toBe('string')
    expect(typeof contract.wire.put.slot).toBe('number')
    expect(contract.wire.put.save).toMatch(/^[A-Za-z0-9_-]{1,64}$/)
    expect(Object.keys(contract.wire.put.knew).length).toBeGreaterThan(0)
    expect(contract.wire.putWithClear.knew_clear).toMatch(
      /^[A-Za-z0-9_-]{1,64}$/,
    )
    expect(contract.wire.putNullClear.knew_clear).toBeNull()
    expect(contract.wire.refusedEmpty).toEqual({ positions: [] })

    expect(contract.client).toHaveLength(35)
    for (const vector of contract.client) {
      expect(typeof vector.name).toBe('string')
      expect(Array.isArray(vector.answer), vector.name).toBe(true)
      expect(
        vector.cleared === undefined ||
          vector.cleared === null ||
          typeof vector.cleared === 'string',
        vector.name,
      ).toBe(true)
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
      expect(
        vector.save.knewClear === undefined ||
          vector.save.knewClear === null ||
          typeof vector.save.knewClear === 'string',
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

  it('matches docs/contracts/library-search-ranking.json wireOrder', () => {
    const contract = loadContract<LibrarySearchRankingContract>(
      'library-search-ranking',
    )
    expect(contract.wireOrder.length).toBeGreaterThan(0)
    for (const vector of contract.wireOrder) {
      const series: SeriesCard[] = vector.series.map((s) => ({
        id: s.id,
        title: s.title,
        works: 1,
        editions: 1,
        aligned: 0,
        added: 1,
        unread: 1,
        cover: null,
      }))
      const unfiled: WorkCard[] = vector.unfiled.map((w) => ({
        id: w.id,
        slug: w.slug,
        title: w.title,
        volume: null,
        aligned: false,
        pages: 100,
        editions: [],
        opens: 'raw',
        unread: true,
      }))
      const tiles = searchTilesOf({
        query: 'test',
        series,
        unfiled,
        order: vector.order,
      })
      const actual = tiles.map((tile) =>
        tile.kind === 'series'
          ? `series:${tile.series.id}`
          : `unfiled:${tile.work.slug}`,
      )
      expect(actual, vector.name).toEqual(vector.expected)
    }
  })
})

// Each case is a full search, so a loaded runner can take seconds.
describe('page-match contract', { timeout: 30_000 }, () => {
  const contract = loadContract<PageMatchContract>('page-match')
  it('shares the thresholds the matcher uses', () => {
    expect(contract.matchScore).toBe(MATCH_SCORE)
    expect(contract.blankDeviation).toBe(BLANK_DEVIATION)
    expect(contract.landscapeAspect).toBe(LANDSCAPE_ASPECT)
    expect(contract.grayHeight).toBe(GRAY_HEIGHT)
  })
  for (const c of contract.cases) {
    it(`measures ${c.name}`, () => {
      const got = measurePair(
        sceneGray(c.a, contract.scenes),
        sceneGray(c.b, contract.scenes),
      )
      expect(got.kind).toBe(c.expect.kind)
      if (got.kind === 'matched' && c.expect.kind === 'matched') {
        expect(Math.abs(got.s - c.expect.s)).toBeLessThanOrEqual(
          contract.tolerance.s,
        )
        expect(Math.abs(got.dx - c.expect.dx)).toBeLessThanOrEqual(
          contract.tolerance.dx,
        )
        expect(Math.abs(got.dy - c.expect.dy)).toBeLessThanOrEqual(
          contract.tolerance.dy,
        )
      }
    })
  }
})
