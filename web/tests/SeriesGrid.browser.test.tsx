import { act } from 'react'
import { MemoryRouter, Route } from 'react-router'
import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { cdp, page, userEvent } from 'vitest/browser'
import * as aboutApi from '../src/about'
// **Required**, the same reason `Config.browser.test.tsx` gives.
import '../src/index.css'
import type { Me } from '../src/api'
import {
  type BrowsePrefs,
  BrowsePrefsContext,
  browseModule,
} from '../src/browseModule'
import { GateContext } from '../src/gate'
import * as library from '../src/library'
import { Series } from '../src/Series'
import { Shell } from '../src/Shell.tsx'
import { ABOUT } from './support/about'
import { settleUntil } from './support/async'
import { columnsOf, rowsOf } from './support/columns'
import { GridWithPanel } from './support/grid'
import { homePage, storedBrowse } from './support/homePage'
import { mount, rerender } from './support/mount'
import { mouse } from './support/mouse'
import { areaOf, overlapOf, pointerRulesAs } from './support/pointer'
import { topLevel } from './support/arrangement'

/**
 * A book's panel on the library page's grid as a browser lays it: the grid's
 * tiles are the series page's volume tiles (`VolumeTile.tsx`), and only the
 * rules `library.css` writes for them place the panel under its tile.
 */

// The build's label at the sidebar's foot asks for the build; answered here.
vi.mock('../src/about', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/about')>()),
  about: vi.fn(),
}))

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  oneSeries: vi.fn(),
  search: vi.fn(),
  work: vi.fn(),
}))

/** A work in no series, with no cover, as every book here is. */
const book = (n: number): library.WorkCard => ({
  id: n,
  slug: `a-lamp-alone-${n}`,
  title: 'A Lamp Alone',
  volume: null,
  aligned: false,
  pages: 180,
  editions: [
    {
      key: 'raw',
      label: 'Raw',
      members: 1,
      pages: 180,
      missing: 0,
      cover: null,
    },
  ],
  opens: 'raw',
  unread: true,
})

/** One series, then nineteen books: at 1280 px six to a row, four rows. */
const BOOKS = Array.from({ length: 19 }, (_, n) => book(n + 1))

/** A reader who may download, and edits nothing. */
const READER: Me = {
  user_id: 1,
  admin: false,
  can_download: true,
  can_stream: true,
  can_stamp: false,
}

beforeEach(() => {
  vi.clearAllMocks()
  vi.mocked(aboutApi.about).mockResolvedValue(ABOUT)
  vi.mocked(library.status).mockResolvedValue({
    libraries: [{ id: 1, name: 'Manga', scanned: true }],
    arrangement: topLevel(1),
    restricted: false,
  })
  vi.mocked(library.home).mockResolvedValue({
    continuing: [],
    added: [],
    read: [],
  })
  vi.mocked(library.grid).mockResolvedValue({
    series: [
      {
        id: 1,
        title: 'A Series',
        works: 3,
        editions: 3,
        aligned: 0,
        added: 1,
        unread: 3,
        cover: null,
      },
    ],
    unfiled: BOOKS,
  })
  vi.mocked(library.work).mockImplementation(async (slug) => ({
    ...(BOOKS.find((w) => w.slug === slug) as library.WorkCard),
    series: null,
    alignments: [],
  }))
})

/** A real input, the React updates it causes drawn inside `act`. */
const real = (input: () => Promise<unknown>) =>
  act(async () => {
    await input()
  })

const rect = (el: Element | null) => {
  if (el === null) throw new Error('nothing drawn')
  return el.getBoundingClientRect()
}

/**
 * The left and right of `area`'s content box, its right to the whole pixel
 * `clientWidth` is rounded to.
 */
const contentOf = (area: Element) => {
  const box = area.getBoundingClientRect()
  const style = getComputedStyle(area)
  const left = box.left + area.clientLeft
  return {
    left: left + parseFloat(style.paddingLeft),
    right: left + area.clientWidth - parseFloat(style.paddingRight),
  }
}

/**
 * The library page at `width` px, its grid drawn and the fonts in. The
 * pointer is moved off every tile first: a tile drawn under it is hovered.
 */
async function drawn(width: number) {
  await mouse.moveTo(0, 0)
  const host = await homePage({ width, who: READER })
  const all = () => [...host.querySelectorAll<HTMLElement>('ul.grid > li')]
  await settleUntil('the grid', () => all().length === 20, 2000)
  await document.fonts.ready
  const main = host.querySelector('.library > main')
  if (main === null) throw new Error('no page area')
  const grid = main.querySelector('ul.grid')
  if (grid === null) throw new Error('no grid')
  return { main, tiles: all(), columns: columnsOf(grid, 144) }
}

/**
 * Opens `tile`'s panel as a mouse does, the pointer onto the tile and then
 * a click on its `i`, and waits for its alignment detail to be read.
 */
async function open(tile: HTMLElement) {
  await real(() =>
    userEvent.hover(tile.querySelector(':scope > .tile-body > a') as Element),
  )
  const i = tile.querySelector(':scope > .tile-body > .panel-open')
  if (i === null) throw new Error('no i on this tile')
  await real(() => userEvent.click(i))
  await settleUntil(
    'the panel’s alignment detail',
    () => {
      const detail = tile.querySelector('.tile-panel .alignment-panel')
      return detail !== null && detail.textContent !== 'Reading…'
    },
    1000,
  )
  return tile.querySelector('.tile-panel') as HTMLElement
}

describe('a book’s panel on the library grid', () => {
  it('a book’s panel opens over the rows below, under its tile, and moves no tile', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { host, tiles } = await drawnFrom(MIXED_COUNTS, {
      width: 1280,
      browse: { showFullGridTitles: true },
    })
    const grid = the(host.querySelector('ul.grid'), 'grid')
    const columns = columnsOf(grid, 144)
    const tile = tiles[1]
    const below = tiles[1 + columns.n]
    // The fixture tells: the tile is a book's, and a row lies below it.
    expect({
      line: tile.querySelector('.meta')?.textContent,
      below: rect(below).top > rect(tile).bottom,
    }).toEqual({ line: 'Book', below: true })

    const boxes = () =>
      tiles.flatMap((t) =>
        [
          t,
          t.querySelector(':scope > :first-child'),
          t.querySelector('.title'),
        ].map((el) => rect(el).toJSON()),
      )
    const before = boxes()
    const where = areaOf(rect(below))
    const panel = await open(tile)

    expect(
      overlapOf(areaOf(rect(panel)), where),
      'the panel over the row below',
    ).toBeGreaterThan(0)
    expect(boxes(), 'every tile, its body and its title').toEqual(before)
    expect(rect(panel).top).toBeCloseTo(rect(tile).bottom + 4, 0)
  })

  it('a book’s panel lies back from its tile’s right edge in the row’s last column at 1280 px', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { main, tiles, columns } = await drawn(1280)
    const last = tiles[columns.n - 1]
    const tile = rect(last)
    // The fixture tells: a book's tile ends the first row, its right edge is
    // the area's, and two tiles and the least gap from its left edge run
    // past the area.
    expect(last.querySelector('.meta')?.textContent).toBe('Book')
    expect(rect(tiles[columns.n]).top).toBeGreaterThan(tile.bottom)
    expect(tile.right).toBeCloseTo(contentOf(main).right, 0)
    expect(tile.left + 2 * tile.width + columns.gap).toBeGreaterThan(
      contentOf(main).right + 0.5,
    )

    const panel = await open(last)
    expect(rect(panel).right).toBeCloseTo(tile.right, 0)
    // Over the column before, not held to the tile's own width.
    expect(rect(panel).left).toBeLessThan(tile.left - tile.width)
    expect(main.scrollWidth, 'the page area scrolls sideways by').toBe(
      main.clientWidth,
    )
  })
})

/**
 * Six series, a row at 1280 px, then fourteen books, so the sixth book ends
 * a row together and apart. One array for the life of the file: a new one
 * would lay the open panel again by itself.
 */
const SWITCHED: library.Tile[] = [
  ...Array.from(
    { length: 6 },
    (_, i): library.Tile => ({
      kind: 'series',
      series: {
        id: i + 1,
        title: 'A Series',
        works: 3,
        editions: 3,
        aligned: 0,
        added: i + 1,
        unread: 3,
        cover: null,
      },
    }),
  ),
  ...BOOKS.slice(0, 14).map((work): library.Tile => ({ kind: 'book', work })),
]

/**
 * `SWITCHED` drawn by `SeriesGrid` in `on-select` mode, together or apart,
 * in `.library > main` beside the sidebar's column as the shell draws it.
 */
const arranged = (seriesAndBooks: BrowsePrefs['seriesAndBooks']) => (
  <BrowsePrefsContext.Provider
    value={{ ...browseModule.defaults, panel: 'on-select', seriesAndBooks }}
  >
    <GateContext.Provider value={{ who: READER, signOut: () => {} }}>
      <div className="library">
        <div className="sidebar-column" />
        <main>
          <MemoryRouter>
            <GridWithPanel tiles={SWITCHED} />
          </MemoryRouter>
        </main>
      </div>
    </GateContext.Provider>
  </BrowsePrefsContext.Provider>
)

describe('a book’s panel through a change of arrangement', () => {
  it('a book’s panel is laid again when the grid goes from together to apart, its right edge in the page area', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    // Off every tile first: a tile drawn under the pointer is entered, and
    // in `on-select` mode that opens its panel.
    await mouse.moveTo(0, 0)
    const was = [window.innerWidth, window.innerHeight] as const
    onTestFinished(() => page.viewport(...was))
    await page.viewport(1280, 844)
    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(arranged('together'))
    })
    if (host === undefined) throw new Error('nothing mounted')
    const main = host.querySelector('.library > main')
    if (main === null) throw new Error('no page area')
    const drawnIn = host
    const sixth = () => {
      const tile = [...drawnIn.querySelectorAll('ul.grid > li')].find(
        (li) => li.querySelector('a[href="/read/a-lamp-alone-6"]') !== null,
      )
      if (tile === undefined) throw new Error('no sixth book')
      return tile
    }
    await document.fonts.ready
    // The fixture tells: the sixth book ends its row.
    expect(rect(sixth()).right).toBeCloseTo(contentOf(main).right, 0)

    await act(async () => {
      sixth().querySelector<HTMLAnchorElement>('a')?.focus()
    })
    await settleUntil(
      'the panel’s alignment detail',
      () => {
        const detail = sixth().querySelector('.tile-panel .alignment-panel')
        return detail !== null && detail.textContent !== 'Reading…'
      },
      1000,
    )
    // The fixture tells: laid back from the tile's right edge, together.
    expect(rect(sixth().querySelector('.tile-panel')).right).toBeCloseTo(
      rect(sixth()).right,
      0,
    )

    rerender(arranged('apart'))
    const area = contentOf(main)
    // The fixture tells: the grid is drawn apart, the sixth book ending a row.
    expect({
      sections: host.querySelectorAll('section').length,
      ends: Math.abs(rect(sixth()).right - area.right) < 0.5,
    }).toEqual({ sections: 2, ends: true })
    expect(
      rect(sixth().querySelector('.tile-panel')).right,
      'the panel’s right edge',
    ).toBeCloseTo(area.right, 0)
    expect(main.scrollWidth, 'the page area scrolls sideways by').toBe(
      main.clientWidth,
    )
  })
})

/** `el`, which the page should have drawn. */
const the = <T extends Element>(el: T | null | undefined, what: string): T => {
  if (el == null) throw new Error(`no ${what}`)
  return el
}

/** An edition with no cover, `missing` of its files gone. */
const editionOf = (key: string, missing = 0): library.EditionCard => ({
  key,
  label: key,
  members: 1,
  pages: 180,
  missing,
  cover: null,
})

/** A work in no series called `title`, in one edition unless given. */
const titled = (
  n: number,
  title: string,
  over: Partial<library.WorkCard> = {},
): library.WorkCard => ({
  ...book(n),
  slug: `book-${n}`,
  title,
  ...over,
})

/** A series of three works, each in one edition, unless given. */
const aSeries = (
  id: number,
  title: string,
  over: Partial<library.SeriesCard> = {},
): library.SeriesCard => ({
  id,
  title,
  works: 3,
  editions: 3,
  aligned: 0,
  added: id,
  unread: 3,
  cover: null,
  ...over,
})

type GridAnswer = Awaited<ReturnType<typeof library.grid>>

/**
 * A series and a book with each mark, a book whose files are gone and a
 * plain one: one row at 1280 px in title order, the aligned book and the
 * aligned series first.
 */
const MARKED: GridAnswer = {
  series: [
    aSeries(1, 'Aligned Series', { aligned: 2, editions: 6 }),
    aSeries(2, 'Editions Series', { editions: 5 }),
  ],
  unfiled: [
    titled(1, 'Aligned Book', {
      aligned: true,
      editions: [editionOf('raw'), editionOf('en')],
    }),
    titled(2, 'Editions Book', {
      editions: [editionOf('raw'), editionOf('en')],
    }),
    titled(3, 'Lost Book', { editions: [editionOf('raw', 1)] }),
    titled(4, 'Plain Book'),
  ],
}

const MIXED_COUNTS: GridAnswer = {
  series: [
    aSeries(1, 'A Journey over the Mountains'),
    aSeries(2, 'D Series'),
    aSeries(3, 'F Series'),
    aSeries(4, 'G Series'),
    aSeries(5, 'I Series'),
    aSeries(6, 'K Series'),
  ],
  unfiled: [
    titled(1, 'B Book'),
    titled(
      2,
      'C The long journey over the mountains and across the sea to a faraway lighthouse',
      { editions: [editionOf('raw', 1), editionOf('en')] },
    ),
    titled(3, 'E Book'),
    titled(4, 'H Book'),
    titled(5, 'J Book'),
    titled(6, 'L Book'),
  ],
}

/** One word longer than a phone's column, which only a break anywhere fits. */
const ONE_LONG_WORD = 'Kagaminokuninoharisugawanokanzenbanjoukan'

/**
 * Eight series, two rows at 1280 px, then three books, the last titled with
 * `ONE_LONG_WORD`.
 */
const SECTIONS: GridAnswer = {
  series: Array.from({ length: 8 }, (_, i) =>
    aSeries(i + 1, `Series ${i + 1}`),
  ),
  unfiled: [titled(1, 'Book 1'), titled(2, 'Book 2'), titled(3, ONE_LONG_WORD)],
}

/** An administrator, whose book panel holds the Title field. */
const ADMIN: Me = { ...READER, admin: true }

/**
 * The library page drawn from `answer` at `width` px for `who` (a reader
 * unless given), every tile in and the fonts loaded, the pointer off every
 * tile; `coverSize` and `browse` stored first, as `homePage` takes them.
 */
async function drawnFrom(
  answer: GridAnswer,
  {
    width,
    who = READER,
    coverSize,
    browse,
  }: {
    width: number
    who?: Me
    coverSize?: number
    browse?: Record<string, unknown>
  },
) {
  vi.mocked(library.grid).mockResolvedValue(answer)
  vi.mocked(library.work).mockImplementation(async (slug) => ({
    ...(answer.unfiled.find((w) => w.slug === slug) as library.WorkCard),
    series: null,
    alignments: [],
  }))
  await mouse.moveTo(0, 0)
  const host = await homePage({ width, who, coverSize, browse })
  const count = answer.series.length + answer.unfiled.length
  const tiles = () => [...host.querySelectorAll<HTMLElement>('ul.grid > li')]
  await settleUntil('the grid', () => tiles().length === count, 2000)
  await document.fonts.ready
  const main = the(
    host.querySelector<HTMLElement>('.library > main'),
    'page area',
  )
  const tileOf = (title: string) =>
    the(
      tiles().find((li) => li.querySelector('.title')?.textContent === title),
      `tile titled ${title}`,
    )
  return { host, main, tiles: tiles(), tileOf }
}

/**
 * `prop`'s computed value for `value` written on a probe in `within`, so
 * the tokens and the em it names resolve as they do there.
 */
function computedAs(within: Element, prop: string, value: string): string {
  const probe = document.createElement('span')
  probe.style.setProperty(prop, value)
  within.append(probe)
  const computed = getComputedStyle(probe).getPropertyValue(prop)
  probe.remove()
  return computed
}

/** `n` to a tenth of a pixel, so a layout's float noise compares equal. */
const tenth = (n: number) => Math.round(n * 10) / 10

/**
 * How far `el`'s box shadows reach past its right edge: each shadow's
 * offset, blur and spread, from the computed `box-shadow`.
 */
function shadowReach(el: Element): number {
  const shadows = getComputedStyle(el).boxShadow.split(/,(?![^(]*\))/)
  return Math.max(
    0,
    ...shadows.map((shadow) => {
      const [x = 0, , blur = 0, spread = 0] = [
        ...shadow.matchAll(/(-?[\d.]+)px/g),
      ].map((m) => Number(m[1]))
      return x + blur + spread
    }),
  )
}

/** The cover box on `tile`. */
const coverIn = (tile: Element) =>
  the(tile.querySelector('.cover-box'), 'cover')

/**
 * The corner `mark` sits in on its cover, 0.25rem in from each edge, or its
 * offsets from the cover's edges where it sits in none.
 */
function cornerOf(mark: Element) {
  const cover = rect(mark.closest('.cover-box'))
  const box = rect(mark)
  const right = tenth(cover.right - box.right)
  const top = tenth(box.top - cover.top)
  const bottom = tenth(cover.bottom - box.bottom)
  if (right === 4 && top === 4) return 'top-right'
  if (right === 4 && bottom === 4) return 'bottom-right'
  return { right, top, bottom }
}

/** What a mark is drawn as: its pill, and the pill's height. */
function pillOf(mark: Element) {
  const style = getComputedStyle(mark)
  return {
    position: style.position,
    border: [
      style.borderTopWidth,
      style.borderTopStyle,
      style.borderTopColor,
      style.borderRightWidth,
      style.borderBottomWidth,
      style.borderLeftWidth,
    ].join(' '),
    corners: style.borderRadius,
    ground: style.backgroundColor,
    colour: style.color,
    size: style.fontSize,
    lineHeight: style.lineHeight,
    padding: style.padding,
    height: tenth(rect(mark).height),
  }
}

describe('the library grid’s tiles as the owner approved them', () => {
  it.each([
    [1280, false, 'together', 6],
    [1280, true, 'together', 6],
    [1280, false, 'apart', 6],
    [1280, true, 'apart', 6],
    [390, false, 'together', 2],
    [390, true, 'together', 2],
    [390, false, 'apart', 2],
    [390, true, 'apart', 2],
  ] as const)(
    'aligns Library counts per visual row with full or clipped titles (%i px, full: %s, %s)',
    async (width, showFullGridTitles, seriesAndBooks, columns) => {
      const { host, main, tileOf } = await drawnFrom(MIXED_COUNTS, {
        width,
        browse: { showFullGridTitles, seriesAndBooks },
      })
      const grids = [...host.querySelectorAll('ul.grid')]
      expect(
        [...host.querySelectorAll('.grid-section > h2')].map(
          (heading) => heading.textContent,
        ),
      ).toEqual(seriesAndBooks === 'apart' ? ['Series', 'Books'] : [])
      const layouts = grids.map((grid) => {
        expect(columnsOf(grid, 144).n).toBe(columns)
        const byTop = new Map<number, Element[]>()
        for (const tile of grid.querySelectorAll(':scope > li')) {
          const top = rect(tile).top
          byTop.set(top, [...(byTop.get(top) ?? []), tile])
        }
        return [...byTop].sort(([a], [b]) => a - b).map(([, row]) => row)
      })
      expect(layouts.map((rows) => rows.map((row) => row.length))).toEqual(
        seriesAndBooks === 'apart'
          ? Array.from({ length: 2 }, () => Array(6 / columns).fill(columns))
          : [Array(12 / columns).fill(columns)],
      )
      expect(main.scrollWidth).toBe(main.clientWidth)
      expect(document.documentElement.scrollWidth).toBeLessThanOrEqual(
        document.documentElement.clientWidth,
      )

      const mixed = [
        tileOf(MIXED_COUNTS.series[0].title),
        tileOf(MIXED_COUNTS.unfiled[0].title),
        tileOf(MIXED_COUNTS.unfiled[1].title),
      ]
      const caption = (tile: Element) =>
        the(tile.querySelector('.title'), 'title')
      const label = (tile: Element) => the(tile.querySelector('.meta'), 'count')
      expect(mixed.map((tile) => label(tile).textContent)).toEqual([
        '3 volumes',
        'Book',
        '2 editions',
      ])
      if (width === 1280 && seriesAndBooks === 'together') {
        expect(layouts[0][0]).toEqual(expect.arrayContaining(mixed))
      }
      const lost = caption(mixed[2])
      const twoLines = 2 * Number.parseFloat(getComputedStyle(lost).lineHeight)
      expect(rect(lost).height).toBeGreaterThan(rect(caption(mixed[1])).height)
      if (showFullGridTitles) {
        expect(rect(lost).height).toBeGreaterThan(twoLines + 1)
      } else {
        expect(Math.abs(rect(lost).height - twoLines)).toBeLessThanOrEqual(0.5)
      }

      for (const row of layouts.flat()) {
        const titles = row.map((tile) => rect(caption(tile)).top)
        expect(titles).toEqual(Array(row.length).fill(titles[0]))
        const counts = row.map((tile) => rect(label(tile)).top)
        expect(
          Math.max(...counts) - Math.min(...counts),
          `count tops in the row starting with ${caption(row[0]).textContent}`,
        ).toBeLessThanOrEqual(0.5)
      }
      if (width === 1280 && seriesAndBooks === 'together') {
        const second = tileOf(MIXED_COUNTS.series[3].title)
        const titleToCount = (tile: Element) =>
          rect(label(tile)).top - rect(caption(tile)).top
        expect(titleToCount(second)).toBeLessThan(titleToCount(mixed[2]))
      }
      const warning = the(mixed[2].querySelector('.unreadable'), 'warning')
      expect(warning).toBeVisible()
      expect(rect(warning).top).toBeGreaterThan(rect(label(mixed[2])).bottom)
    },
  )

  it('a series tile draws its stack and a book tile none', async () => {
    const { main, tileOf } = await drawnFrom(MARKED, { width: 1280 })
    const series = tileOf('Editions Series')
    const book = tileOf('Plain Book')
    const shadow = (el: Element | null) =>
      getComputedStyle(the(el, 'box')).boxShadow
    // Two sheets' edges up and to the right of the cover, each a hairline
    // ring round the ground the page is drawn on.
    expect(shadow(coverIn(series)), 'the series’ cover').toBe(
      computedAs(
        main,
        'box-shadow',
        '3px -3px 0 -1px var(--surface), 3px -3px 0 0 var(--line-strong), 6px -6px 0 -1px var(--surface), 6px -6px 0 0 var(--line)',
      ),
    )
    expect({
      seriesTile: shadow(series),
      seriesLink: shadow(series.querySelector('a[href^="/series/"]')),
      bookCover: shadow(coverIn(book)),
      bookTile: shadow(book),
    }).toEqual({
      seriesTile: 'none',
      seriesLink: 'none',
      bookCover: 'none',
      bookTile: 'none',
    })
  })

  it.each([
    ['the default cover size', undefined],
    ['the slider’s least, 96 px', 96],
    ['the slider’s most, 240 px', 240],
  ] as const)(
    'the stack moves nothing: a series and a book in one row share the cover’s box and the title’s top, at %s',
    async (_, coverSize) => {
      const { tileOf } = await drawnFrom(MARKED, { width: 1280, coverSize })
      const series = tileOf('Aligned Series')
      const book = tileOf('Aligned Book')
      // The fixture tells: the two share a row, the covers at the size asked.
      expect(rect(series).top).toBe(rect(book).top)
      expect(rect(coverIn(book)).width).toBeCloseTo(coverSize ?? 144, 0)
      const laid = (tile: Element) => {
        const cover = rect(coverIn(tile))
        return {
          coverTop: cover.top,
          coverWidth: cover.width,
          coverHeight: cover.height,
          titleTop: rect(tile.querySelector('.title')).top,
        }
      }
      expect(laid(series)).toEqual(laid(book))
    },
  )

  it('apart, each heading sits above its section’s first row, and Books starts below Series’ last row', async () => {
    const { host } = await drawnFrom(SECTIONS, {
      width: 1280,
      browse: { seriesAndBooks: 'apart' },
    })
    const sections = [...host.querySelectorAll('section.grid-section')]
    const headings = sections.map((s) =>
      the(s.querySelector(':scope > h2'), 'heading'),
    )
    const rows = sections.map((s) =>
      rowsOf([...s.querySelectorAll(':scope > ul.grid > li')]),
    )
    // The fixture tells: Series in two rows, then Books in one.
    expect(headings.map((h) => h.textContent)).toEqual(['Series', 'Books'])
    expect(rows.map((r) => r.length)).toEqual([2, 1])
    // 12 px down to each first row, clear of a stack's 6 px of sheets.
    expect(
      rows.map((r, i) => tenth(r[0][0].top - rect(headings[i]).bottom)),
      'from each heading down to its first row',
    ).toEqual([12, 12])
    const seriesEnd = Math.max(...rows[0][1].map((box) => box.bottom))
    expect(
      tenth(rect(sections[1]).top - seriesEnd),
      'from Series’ last row down to Books',
    ).toBe(24)
  })

  it('at phone size the tiles, the stack and the headings stay inside the column', async () => {
    onTestFinished(pointerRulesAs('phone'))
    const { host, main, tiles } = await drawnFrom(SECTIONS, {
      width: 390,
      browse: { seriesAndBooks: 'apart' },
    })
    const area = contentOf(main)
    // The page area's padding box: what of it is drawn, sheets included.
    const drawnLeft = rect(main).left + main.clientLeft
    const drawnRight = drawnLeft + main.clientWidth
    const outside = (
      box: { left: number; right: number },
      left: number,
      right: number,
    ) => box.left < left - 0.5 || box.right > right + 0.5
    const named = (el: Element) =>
      el.querySelector('.title')?.textContent ?? el.textContent
    // The fixture tells: two columns.
    expect(columnsOf(the(host.querySelector('ul.grid'), 'grid'), 144).n).toBe(2)
    expect(
      tiles.filter((t) => outside(rect(t), area.left, area.right)).map(named),
      'tiles outside the column',
    ).toEqual([])
    expect(
      [...host.querySelectorAll('section.grid-section > h2')]
        .filter((h) => outside(rect(h), area.left, area.right))
        .map(named),
      'headings outside the column',
    ).toEqual([])
    // The sheets are shadows, so they reach past the cover's box without
    // widening anything: read how far from the shadows themselves.
    expect(
      [...host.querySelectorAll('.cover-stack')]
        .filter((stack) => {
          const cover = rect(stack)
          return outside(
            { left: cover.left, right: cover.right + shadowReach(stack) },
            drawnLeft,
            drawnRight,
          )
        })
        .map((stack) => named(the(stack.closest('li'), 'tile'))),
      'stacks past the page area',
    ).toEqual([])
    // A word with no break in it reaches past its tile's box, not its tile.
    expect(
      [...host.querySelectorAll('ul.grid > li :is(.title, .meta)')]
        .filter((words) => {
          const range = document.createRange()
          range.selectNodeContents(words)
          return outside(range.getBoundingClientRect(), area.left, area.right)
        })
        .map((words) => words.textContent),
      'words past the column',
    ).toEqual([])
    expect(main.scrollWidth, 'the page area scrolls sideways by').toBe(
      main.clientWidth,
    )
  })

  it('draws ⇄ and the editions mark at the cover’s top-right on a book and on a series, as on a volume', async () => {
    const { tileOf } = await drawnFrom(MARKED, { width: 1280 })
    const mark = (title: string, which: string) =>
      the(tileOf(title).querySelector(`.cover-box > ${which}`), which)
    expect(
      [
        mark('Aligned Book', '.aligned'),
        mark('Editions Book', '.multi-edition'),
        mark('Aligned Series', '.aligned'),
        mark('Editions Series', '.multi-edition'),
      ].map(cornerOf),
    ).toEqual(['top-right', 'top-right', 'top-right', 'top-right'])
  })

  /** The two marks share one place, so they are drawn as one pill. */
  it('draws the editions mark as ⇄’s pill, on a book and on a series: its border, corners, ground, colour and height', async () => {
    const { tileOf } = await drawnFrom(MARKED, { width: 1280 })
    const mark = (title: string, which: string) =>
      the(tileOf(title).querySelector(`.cover-box > ${which}`), which)
    const bookAligned = mark('Aligned Book', '.aligned')
    const bookEditions = mark('Editions Book', '.multi-edition')
    expect([
      pillOf(bookEditions),
      pillOf(mark('Editions Series', '.multi-edition')),
    ]).toEqual([
      pillOf(bookAligned),
      pillOf(mark('Aligned Series', '.aligned')),
    ])
    // The icon takes ⇄'s advance, so a book's two pills are one width.
    expect(rect(bookEditions).width).toBeCloseTo(rect(bookAligned).width, 0)
  })

  /**
   * In ⇄'s colour and weight, as its kin in one place. Drawn, not a glyph
   * (O179), so each sheet is read from its own computed style.
   */
  it('draws the editions icon as two sheets at a cover’s 2:3, as wide as ⇄, stroked as ⇄ in the pill’s colour, the back one cut where the front covers it', async () => {
    const { tileOf } = await drawnFrom(MARKED, { width: 1280 })
    const mark = the(
      tileOf('Editions Book').querySelector('.cover-box > .multi-edition'),
      'editions mark',
    )
    const sheets = the(mark.querySelector(':scope > .sheets'), 'icon')
    const em = parseFloat(getComputedStyle(mark).fontSize)
    // The fixture tells: the pill's text size, 0.75rem.
    expect(em).toBe(12)
    const box = rect(sheets)
    expect(
      { width: tenth(box.width), height: tenth(box.height) },
      'the icon’s box',
    ).toEqual({ width: tenth(em), height: tenth(0.8 * em) })
    const sheet = (pseudo: '::before' | '::after') => {
      const style = getComputedStyle(sheets, pseudo)
      return {
        content: style.content,
        position: style.position,
        width: tenth(parseFloat(style.width)),
        height: tenth(parseFloat(style.height)),
        left: tenth(parseFloat(style.left)),
        top: tenth(parseFloat(style.top)),
        corners: style.borderRadius,
        stroke: style.boxShadow,
        cut: style.clipPath,
      }
    }
    const stroke = computedAs(
      mark,
      'box-shadow',
      'inset 0 0 0 0.05em currentColor',
    )
    // The back sheet at the top-right, the front at the bottom-left.
    expect(sheet('::before'), 'the back sheet').toEqual({
      content: '""',
      position: 'absolute',
      width: tenth(0.4 * em),
      height: tenth(0.6 * em),
      left: tenth(0.4 * em),
      top: 0,
      corners: '1px',
      stroke,
      cut: computedAs(
        sheets,
        'clip-path',
        'polygon(0 0, 100% 0, 100% 100%, 0.2em 100%, 0.2em 0.2em, 0 0.2em)',
      ),
    })
    expect(sheet('::after'), 'the front sheet').toEqual({
      content: '""',
      position: 'absolute',
      width: tenth(0.4 * em),
      height: tenth(0.6 * em),
      left: tenth(0.2 * em),
      top: tenth(0.2 * em),
      corners: '1px',
      stroke,
      cut: 'none',
    })
  })

  /**
   * An administrator's Title field in a book's panel is a form field, drawn
   * as the rest of the form, not as the tile's title.
   */
  it('keeps the title face to a book’s own title, readable or not, and an administrator’s Title field in its panel in the form’s', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { main, tileOf } = await drawnFrom(MARKED, {
      width: 1280,
      who: ADMIN,
    })
    const face = (el: Element | null) => {
      const style = getComputedStyle(the(el, 'text'))
      return { family: style.fontFamily, weight: style.fontWeight }
    }
    const titleFace = {
      family: computedAs(main, 'font-family', 'var(--font-title)'),
      weight: '600',
    }
    // The fixture tells: the lost book draws no link.
    expect(tileOf('Lost Book').querySelector('.tile-unreadable')).not.toBeNull()
    expect([
      face(tileOf('Plain Book').querySelector('.title')),
      face(tileOf('Lost Book').querySelector('.title')),
    ]).toEqual([titleFace, titleFace])

    const tile = tileOf('Plain Book')
    await open(tile)
    await settleUntil(
      'the book’s editor',
      () => tile.querySelector('.metadata-editor') !== null,
      1000,
    )
    const field = the(tile.querySelector('label.field.title'), 'Title field')
    expect(face(field), 'the Title field').toEqual(face(field.closest('form')))
  })
})

/**
 * A book's `i` and ↓ are a volume's by the rules `library.css` writes for
 * `.grid` beside `.volumes`, so each is read here on the library grid, as
 * `Series.tile.browser.test.tsx` reads a volume's on the series page.
 */
describe('a book’s controls on the library grid', () => {
  /** A control's border, corners and ground. */
  const lookOf = (el: Element) => {
    const style = getComputedStyle(el)
    return {
      border: `${style.borderTopWidth} ${style.borderTopStyle} ${style.borderTopColor}`,
      corners: style.borderRadius,
      ground: style.backgroundColor,
    }
  }
  /** The look `library.css` gives a volume's ↓, its tokens read in `within`. */
  const controlIn = (within: Element) => ({
    border: `1px solid ${computedAs(within, 'color', 'var(--line-strong)')}`,
    corners: computedAs(within, 'border-radius', 'var(--radius-control)'),
    ground: computedAs(within, 'background-color', 'var(--surface)'),
  })

  it.each([
    ['button', ':scope > .tile-body > .panel-open'],
    ['off', ':scope > .tile-body > a.get'],
  ] as const)(
    'gives a book’s corner control a finger’s 44 px on a phone, panel %s',
    async (panel, control) => {
      onTestFinished(pointerRulesAs('phone'))
      const { tileOf } = await drawnFrom(MARKED, {
        width: 390,
        browse: { panel },
      })
      const box = rect(
        the(tileOf('Plain Book').querySelector(control), 'corner control'),
      )
      expect({ width: tenth(box.width), height: tenth(box.height) }).toEqual({
        width: 44,
        height: 44,
      })
    },
  )

  it('draws a book’s corner ↓ as a volume’s: bordered, on the control ground, 24 px, its arrow centred', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { tileOf } = await drawnFrom(MARKED, {
      width: 1280,
      browse: { panel: 'off' },
    })
    const get = the(
      tileOf('Plain Book').querySelector(':scope > .tile-body > a.get'),
      '↓',
    )
    const style = getComputedStyle(get)
    const box = rect(get)
    expect({
      ...lookOf(get),
      width: tenth(box.width),
      height: tenth(box.height),
      centred: [style.alignItems, style.justifyContent],
    }).toEqual({
      ...controlIn(the(get.parentElement, 'tile body')),
      width: 24,
      height: 24,
      centred: ['center', 'center'],
    })
  })

  it('draws a book’s ↓ Download at its panel’s foot as a volume’s, bordered on the control ground', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { tileOf } = await drawnFrom(MARKED, { width: 1280 })
    const panel = await open(tileOf('Plain Book'))
    const get = the(panel.querySelector(':scope > a.get'), '↓ Download')
    expect(lookOf(get)).toEqual(controlIn(panel))
  })
})

/** `el`'s style once its transitions, a beat's wait included, have run. */
const settled = (el: Element) => {
  for (const a of el.getAnimations()) a.finish()
  return getComputedStyle(el)
}

/** Every mark on the covers in `within`, ⇄ and the editions mark. */
const marksIn = (within: Element) => [
  ...within.querySelectorAll<HTMLElement>(
    'ul.grid .cover-box :is(.aligned, .multi-edition)',
  ),
]

/** Each of `marks`' opacity, pointer and visibility, once its fade has run. */
const shownAs = (marks: Element[]) => ({
  opacity: marks.map((mark) => settled(mark).opacity),
  pointer: marks.map((mark) => settled(mark).pointerEvents),
  visibility: marks.map((mark) => settled(mark).visibility),
})

/**
 * `n` marks shown, or hidden, as `shownAs` reads them. A hidden mark stays
 * visible: opacity alone hides it, so its title stays in the accessible tree
 * and it fades out after the beat rather than going at once.
 */
const shown = (n: number) => ({
  opacity: Array(n).fill('1'),
  pointer: Array(n).fill('auto'),
  visibility: Array(n).fill('visible'),
})
const hidden = (n: number) => ({
  opacity: Array(n).fill('0'),
  pointer: Array(n).fill('none'),
  visibility: Array(n).fill('visible'),
})

/** Each of `marks`' transition delay: `0s` where it shows at once. */
const delaysOf = (marks: Element[]) =>
  marks.map((mark) => getComputedStyle(mark).transitionDelay)

/** The real mouse to the middle of `el`. */
const pointAt = (el: Element) => {
  const box = rect(el)
  return real(() =>
    mouse.moveTo(box.left + box.width / 2, box.top + box.height / 2),
  )
}

/** A real press and release of the mouse's button at the middle of `el`. */
async function clickAt(el: Element) {
  await pointAt(el)
  await real(() => mouse.press())
  await real(() => mouse.release())
}

/** Each mark's kind and the title of the tile it is on. */
const marked = (marks: Element[]) =>
  marks.map((mark) => [
    mark.className,
    mark.closest('li')?.querySelector('.title')?.textContent,
  ])

/** The library page's chips: off every tile, and off the grid. */
const chipsIn = (host: Element) =>
  the(host.querySelector('.library-chips'), 'chips')

/** Aligned Series' own page: three volumes, the first two aligned. */
const ALIGNED_SERIES = {
  series: {
    ...aSeries(1, 'Aligned Series', { aligned: 2 }),
    titles: [],
  },
  works: [1, 2, 3].map(
    (n): library.WorkCard => ({
      ...book(100 + n),
      slug: `aligned-series-v${n}`,
      title: `Aligned Series v${n}`,
      volume: n,
      aligned: n < 3,
    }),
  ),
}

it('shares full grid titles across Library, search and series View', async () => {
  const long = (kind: string) =>
    `${kind}: The long journey over the mountains and across the sea to a faraway lighthouse`
  const series = aSeries(1, long('Series'))
  const readable = titled(1, long('Readable book'))
  const unreadable = titled(2, long('Unreadable book'), {
    editions: [editionOf('raw', 1)],
  })
  const volume = titled(3, long('Volume'), { volume: 1 })
  const grid = { series: [series], unfiled: [readable, unreadable] }
  vi.mocked(library.grid).mockResolvedValue(grid)
  vi.mocked(library.search).mockResolvedValue({ ...grid, query: 'journey' })
  vi.mocked(library.oneSeries).mockResolvedValue({
    series: { ...series, titles: [] },
    works: [volume],
  })
  const host = await homePage({
    width: 1280,
    who: READER,
    browse: { showFullGridTitles: 'true' },
    routes: (
      <Route
        path="/series/:id"
        element={
          <Shell>
            <Series />
          </Shell>
        }
      />
    ),
  })
  await settleUntil(
    'the three Library tiles',
    () => host.querySelectorAll('ul.grid > li').length === 3,
    2000,
  )
  await document.fonts.ready

  const view = page.getByRole('button', { name: 'View' })
  const box = page.getByRole('checkbox', { name: 'Show full grid titles' })
  const titles = (list: Element, expected: string[], full: boolean) => {
    expect(list.getAttribute('data-full-titles')).toBe(full ? '' : null)
    const captions = [...list.querySelectorAll('.title')]
    expect(captions.map((caption) => caption.textContent).sort()).toEqual(
      [...expected].sort(),
    )
    for (const caption of captions) {
      const twoLines =
        2 * Number.parseFloat(getComputedStyle(caption).lineHeight)
      const height = rect(caption).height
      if (full) {
        expect(height, caption.textContent).toBeGreaterThan(twoLines + 1)
      } else {
        expect(
          Math.abs(height - twoLines),
          caption.textContent,
        ).toBeLessThanOrEqual(1)
      }
    }
  }
  const libraryList = the(host.querySelector('ul.grid'), 'Library grid')
  const libraryTitles = [series.title, readable.title, unreadable.title]
  titles(libraryList, libraryTitles, false)
  const link = the(libraryList.querySelector('.tile-body > a'), 'reader link')
  expect(link).toHaveAccessibleName(`${readable.title} Book`)
  const lost = the(
    libraryList.querySelector('.tile-unreadable'),
    'unreadable tile',
  )
  const warning = the(lost.querySelector('.unreadable'), 'unreadable warning')
  expect(warning).toBeVisible()
  expect(warning).toHaveTextContent('files missing — cannot be opened')
  expect(lost.closest('li')?.querySelector('a[href^="/book/"]')).toBeNull()

  await real(() => view.click())
  const input = box.element()
  expect(input).toBeInstanceOf(HTMLInputElement)
  expect(input).not.toBeChecked()
  await real(() => box.click())
  expect(input).toBeChecked()
  expect(storedBrowse().showFullGridTitles).toBe(true)
  titles(libraryList, libraryTitles, true)
  await real(() =>
    page
      .getByRole('combobox', { name: 'Series and books' })
      .selectOptions('apart'),
  )
  await real(() => userEvent.keyboard('{Escape}'))
  await real(() =>
    page.getByRole('searchbox', { name: 'Search' }).fill('journey'),
  )
  await settleUntil(
    'the two Apart search lists',
    () => host.querySelectorAll('.search-hits ul.grid').length === 2,
    2000,
  )
  const [seriesHits, bookHits] = host.querySelectorAll('.search-hits ul.grid')
  titles(seriesHits, [series.title], true)
  titles(bookHits, [readable.title, unreadable.title], true)

  await real(() =>
    page.getByRole('link', { name: new RegExp(series.title) }).click(),
  )
  await settleUntil(
    'the series volume',
    () => host.querySelector('.volumes > li') !== null,
    2000,
  )
  const volumes = the(host.querySelector('ul.volumes'), 'series volumes')
  titles(volumes, [volume.title], true)
  await real(() => view.click())
  expect(box.element()).toBeChecked()
  await real(() => page.getByRole('button', { name: 'Reset' }).click())
  expect(box.element()).not.toBeChecked()
  expect(storedBrowse().showFullGridTitles).toBe(false)
  titles(volumes, [volume.title], false)
})

/**
 * The library grid's marks wait for a pointer as a series page's do (O416):
 * over a tile, or keyboard focus among the tiles, shows every mark in the
 * grid. One "Always show aligned" holds them on both pages.
 */
describe('the library grid’s marks, where every pointer hovers', () => {
  it('hides every mark on the grid, a series’ and a book’s, until the mouse is over a tile, then shows them all at once', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { host, tileOf } = await drawnFrom(MARKED, { width: 1280 })
    const marks = marksIn(host)
    // The fixture tells: each mark on a series and on a book, and the tile
    // pointed at carries none.
    expect(marked(marks)).toEqual([
      ['aligned', 'Aligned Book'],
      ['aligned', 'Aligned Series'],
      ['multi-edition', 'Editions Book'],
      ['multi-edition', 'Editions Series'],
    ])
    expect(shownAs(marks), 'at rest').toEqual(hidden(4))

    await pointAt(coverIn(tileOf('Plain Book')))
    expect(shownAs(marks), 'over a book').toEqual(shown(4))
    // The beat is for hiding: shown, no mark waits.
    expect(delaysOf(marks), 'over a book, at once').toEqual(Array(4).fill('0s'))

    await pointAt(coverIn(tileOf('Aligned Series')))
    expect(shownAs(marks), 'over a series').toEqual(shown(4))
  })

  /**
   * The list's box takes in its gaps and the empty tracks of a short last
   * row, where no cover is: a pointer there is over no tile, as on a series
   * page.
   */
  it.each(['the empty tracks of a short last row', 'a column gap'] as const)(
    'shows no mark on the grid once the mouse has gone from a tile to %s, in the list but in no tile',
    async (spot) => {
      onTestFinished(pointerRulesAs('mouse'))
      const { host, tiles } = await drawnFrom(
        { series: MARKED.series, unfiled: MARKED.unfiled.slice(0, 2) },
        { width: 1280 },
      )
      const list = the(host.querySelector('ul.grid'), 'grid')
      const marks = marksIn(host)
      const row = rect(coverIn(tiles[0]))
      const y = row.top + row.height / 2
      const x =
        spot === 'a column gap'
          ? (rect(tiles[0]).right + rect(tiles[1]).left) / 2
          : rect(list).right - 2
      // The fixture tells: four tiles, each marked, in a short row, so the
      // list runs on past its last tile; and the spot is the list's own.
      expect(marks).toHaveLength(4)
      expect(rect(list).right - rect(tiles[3]).right).toBeGreaterThan(144)
      expect(document.elementFromPoint(x, y)).toBe(list)
      await pointAt(coverIn(tiles[0]))
      expect(shownAs(marks), 'over a tile').toEqual(shown(4))

      await real(() => mouse.moveTo(x, y))
      expect(shownAs(marks), 'the beat and the fade run').toEqual(hidden(4))
    },
  )

  it('hides the mark on a book whose files are gone until the mouse is over a tile, as a readable book’s', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { host, tileOf } = await drawnFrom(
      {
        series: [],
        unfiled: [
          titled(1, 'Aligned Book', {
            aligned: true,
            editions: [editionOf('raw'), editionOf('en')],
          }),
          titled(2, 'Lost Aligned Book', {
            aligned: true,
            editions: [editionOf('raw', 1), editionOf('en')],
          }),
        ],
      },
      { width: 1280 },
    )
    const marks = marksIn(host)
    // The fixture tells: the lost book is drawn with no link, and both
    // books carry ⇄.
    expect(
      tileOf('Lost Aligned Book').querySelector('.tile-unreadable'),
    ).not.toBeNull()
    expect(marked(marks)).toEqual([
      ['aligned', 'Aligned Book'],
      ['aligned', 'Lost Aligned Book'],
    ])
    expect(shownAs(marks), 'at rest').toEqual(hidden(2))

    await pointAt(coverIn(tileOf('Aligned Book')))
    expect(shownAs(marks), 'over a tile').toEqual(shown(2))
  })

  it('shows every mark on the grid while keyboard focus is among its tiles, the pointer off them', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { host, tileOf } = await drawnFrom(MARKED, { width: 1280 })
    const marks = marksIn(host)
    expect(shownAs(marks), 'at rest').toEqual(hidden(4))
    const from = the(tileOf('Aligned Series').querySelector('a'), 'link')
    await real(async () => {
      from.focus()
    })
    await real(() => userEvent.keyboard('{Tab}'))
    // The fixture tells: Tab went on to the next tile's link.
    expect(document.activeElement).toBe(
      tileOf('Editions Book').querySelector(':scope > .tile-body > a'),
    )
    expect(shownAs(marks), 'focus among the tiles').toEqual(shown(4))
  })

  it('holds one Always show aligned for both pages: ticked in the library’s View by real clicks, it keeps the grid’s marks shown, and the series page’s box is ticked', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    vi.mocked(library.oneSeries).mockResolvedValue(ALIGNED_SERIES)
    vi.mocked(library.grid).mockResolvedValue(MARKED)
    await mouse.moveTo(0, 0)
    const host = await homePage({
      width: 1280,
      who: READER,
      routes: (
        <Route
          path="/series/:id"
          element={
            <Shell>
              <Series />
            </Shell>
          }
        />
      ),
    })
    await settleUntil(
      'the grid',
      () => host.querySelectorAll('ul.grid > li').length === 6,
      2000,
    )
    await document.fonts.ready
    await pointAt(chipsIn(host))
    expect(shownAs(marksIn(host)), 'at rest').toEqual(hidden(4))

    await clickAt(the(host.querySelector('.page-head .view-button'), 'View'))
    const box = page
      .getByRole('checkbox', { name: 'Always show aligned' })
      .element() as HTMLInputElement
    expect(box.checked).toBe(false)
    await clickAt(box)
    expect(box.checked).toBe(true)
    await expect.poll(() => storedBrowse().alwaysShowAligned).toBe(true)
    await real(() => userEvent.keyboard('{Escape}'))
    await pointAt(chipsIn(host))
    expect(
      [...host.querySelectorAll('ul.grid')].map((ul) =>
        ul.getAttribute('data-aligned'),
      ),
    ).toEqual(['always'])
    expect(shownAs(marksIn(host)), 'ticked, the pointer off').toEqual(shown(4))

    const tile = [...host.querySelectorAll('ul.grid > li')].find(
      (li) => li.querySelector('.title')?.textContent === 'Aligned Series',
    )
    await clickAt(coverIn(the(tile, 'Aligned Series')))
    await settleUntil(
      'the series page',
      () => host.querySelectorAll('.volumes > li').length === 3,
      2000,
    )
    await pointAt(the(host.querySelector('.page-head h1'), 'heading'))
    const volumeMarks = [
      ...host.querySelectorAll('.volumes .cover-box .aligned'),
    ]
    expect(volumeMarks).toHaveLength(2)
    expect(shownAs(volumeMarks), 'the series page’s, the pointer off').toEqual(
      shown(2),
    )
    await clickAt(the(host.querySelector('.page-head .view-button'), 'View'))
    expect(
      (
        page
          .getByRole('checkbox', { name: 'Always show aligned' })
          .element() as HTMLInputElement
      ).checked,
      'the series page’s box',
    ).toBe(true)
  })

  it.each([
    ['phone', 390],
    ['touch laptop', 1280],
  ] as const)(
    'keeps every mark on the grid shown on a %s, the pointer off the grid',
    async (device, width) => {
      onTestFinished(pointerRulesAs(device))
      const { host } = await drawnFrom(MARKED, { width })
      expect(shownAs(marksIn(host))).toEqual(shown(4))
    },
  )

  /**
   * Read from the computed style rather than timed, as the series page's
   * beat is: the grid's marks keep the beat and drop the fade under
   * reduced motion.
   */
  it('keeps the grid’s marks’ beat and drops their fade under reduced motion', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { host } = await drawnFrom(MARKED, { width: 1280 })
    const marks = marksIn(host)
    const timing = () =>
      marks.map((mark) => {
        const style = getComputedStyle(mark)
        return [style.transitionDuration, style.transitionDelay]
      })
    // The fixture tells: four marks, each hidden, fading after the beat.
    expect(timing()).toEqual(Array(4).fill(['0.12s', '0.15s']))
    const asks = (value: string) =>
      cdp().send('Emulation.setEmulatedMedia', {
        features: [{ name: 'prefers-reduced-motion', value }],
      })
    onTestFinished(async () => {
      await asks('')
    })
    await asks('reduce')
    expect(window.matchMedia('(prefers-reduced-motion: reduce)').matches).toBe(
      true,
    )
    expect(timing(), 'reduced motion').toEqual(Array(4).fill(['0s', '0.15s']))
  })

  it('shows the marks in both lists, kept apart, while the mouse is over a tile in either or keyboard focus is among either’s tiles', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { host, tileOf } = await drawnFrom(MARKED, {
      width: 1280,
      browse: { seriesAndBooks: 'apart' },
    })
    const lists = [...host.querySelectorAll('section.grid-section')].map(
      marksIn,
    )
    const [inSeries, inBooks] = lists
    // The fixture tells: two lists, each with both marks.
    expect(lists.map(marked)).toEqual([
      [
        ['aligned', 'Aligned Series'],
        ['multi-edition', 'Editions Series'],
      ],
      [
        ['aligned', 'Aligned Book'],
        ['multi-edition', 'Editions Book'],
      ],
    ])
    expect(shownAs([...inSeries, ...inBooks]), 'at rest').toEqual(hidden(4))

    await pointAt(coverIn(tileOf('Editions Series')))
    expect(shownAs(inBooks), 'Books’, over a series').toEqual(shown(2))
    // One reveal: the other list's marks come at once, as the hovered one's.
    expect(
      [delaysOf(inSeries), delaysOf(inBooks)],
      'Series’ and Books’, over a series, at once',
    ).toEqual([
      ['0s', '0s'],
      ['0s', '0s'],
    ])

    await pointAt(coverIn(tileOf('Plain Book')))
    expect(shownAs(inSeries), 'Series’, over a book').toEqual(shown(2))

    await pointAt(chipsIn(host))
    // The fixture tells: off the grid, no mark shows.
    expect(shownAs([...inSeries, ...inBooks])).toEqual(hidden(4))
    const from = the(
      tileOf('Plain Book').querySelector<HTMLElement>(
        ':scope > .tile-body > a',
      ),
      'link',
    )
    await real(async () => {
      from.focus()
    })
    await real(() => userEvent.keyboard('{Tab}'))
    // The fixture tells: Tab went on to the book's own i, in Books.
    expect(document.activeElement).toBe(
      tileOf('Plain Book').querySelector(':scope > .tile-body > .panel-open'),
    )
    expect(shownAs(inSeries), 'Series’, focus among the books').toEqual(
      shown(2),
    )
  })

  /**
   * Kept apart, the reveal is a tile's in either list, never the box's: the
   * box takes in the headings and the room between the sections, where no
   * cover is.
   */
  it.each(['the Books heading', 'the room between the sections'] as const)(
    'shows no mark, kept apart, once the mouse has gone from a tile to %s',
    async (spot) => {
      onTestFinished(pointerRulesAs('mouse'))
      const { host, tileOf } = await drawnFrom(MARKED, {
        width: 1280,
        browse: { seriesAndBooks: 'apart' },
      })
      const box = the(host.querySelector('.grid-apart'), 'apart box')
      const [series, books] = [...box.querySelectorAll('section.grid-section')]
      const heading = the(books?.querySelector(':scope > h2'), 'Books heading')
      const marks = marksIn(host)
      const at =
        spot === 'the Books heading'
          ? {
              x: rect(heading).left + 20,
              y: rect(heading).top + rect(heading).height / 2,
            }
          : {
              x: rect(box).left + rect(box).width / 2,
              y: (rect(series).bottom + rect(books).top) / 2,
            }
      // The fixture tells: the Books heading is Books', the spot is the
      // heading's or the box's own, and every mark is in the box.
      expect(heading.textContent).toBe('Books')
      expect(document.elementFromPoint(at.x, at.y)).toBe(
        spot === 'the Books heading' ? heading : box,
      )
      expect(marks).toHaveLength(4)
      await pointAt(coverIn(tileOf('Plain Book')))
      expect(shownAs(marks), 'over a tile').toEqual(shown(4))

      await real(() => mouse.moveTo(at.x, at.y))
      expect(shownAs(marks), 'the beat and the fade run').toEqual(hidden(4))
    },
  )
})
