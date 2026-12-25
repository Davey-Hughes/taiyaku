import { act } from 'react'
import { MemoryRouter, Route, Routes } from 'react-router'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import type { Me } from '../src/api'
import {
  type BrowsePrefs,
  BrowsePrefsContext,
  browseModule,
} from '../src/browseModule'
import { Cover } from '../src/Cover'
import { GateContext } from '../src/gate'
import * as library from '../src/library'
import { Series } from '../src/Series'
import { SeriesGrid } from '../src/SeriesGrid'
import { useCoverSelection } from '../src/useCoverSelection'
import { useGridPanel } from '../src/volumeTile'
import { flush, land } from './support/async'
import { mount, rerender } from './support/mount'

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  // A book's panel reads its work as it opens.
  work: vi.fn(),
  oneSeries: vi.fn(),
  markCovers: vi.fn(),
}))

// The real cover, counted: each call is one drawing of the tile it is on, so
// the calls by title say which tiles a change drew again.
vi.mock('../src/Cover', async (importOriginal) => {
  const real = await importOriginal<typeof import('../src/Cover')>()
  return { ...real, Cover: vi.fn(real.Cover) }
})

const coverOf = (slug: string) =>
  `/api/works/${slug}/raw/pages/0/thumb?v=c0ffee-0-1`

const book = (id: number, title: string, slug: string): library.Tile => ({
  kind: 'book',
  work: {
    id,
    slug,
    title,
    volume: null,
    aligned: false,
    pages: 180,
    editions: [
      {
        key: 'raw',
        label: 'raw',
        members: 1,
        pages: 180,
        missing: 0,
        cover: coverOf(slug),
      },
    ],
    opens: 'raw',
    unread: true,
  },
})

const series = (id: number, title: string): library.Tile => ({
  kind: 'series',
  series: {
    id,
    title,
    works: 3,
    editions: 3,
    aligned: 0,
    added: 10,
    unread: 3,
    cover: coverOf(`series-${id}-v01`),
  },
})

const READER: Me = {
  user_id: 1,
  admin: false,
  can_download: true,
  can_stream: true,
  can_stamp: false,
}

// One array for the life of the file, as Library hands the grid the same
// tiles until its answer, chip or sort changes.
const TILES = [
  series(1, 'Middle Series'),
  book(1, 'Winter Lamp', 'winter-lamp'),
  book(2, 'Autumn Lamp', 'autumn-lamp'),
  series(2, 'Late Series'),
]
const TITLES = ['Middle Series', 'Winter Lamp', 'Autumn Lamp', 'Late Series']

const PREFS: BrowsePrefs = { ...browseModule.defaults, panel: 'on-select' }

/**
 * The library page's grid, to mount and to draw again. Made in a function
 * because `useComponentExportOnlyModules` refuses an unexported component at
 * module scope, and once, so that drawing it again keeps the grid mounted.
 */
const page = (() => {
  /** The grid as Library holds it: its panel and its selection beside it. */
  function Grid(drawing: {
    tiles: readonly library.Tile[]
    narrow: library.Narrow | undefined
  }) {
    const state = useGridPanel(drawing)
    const selection = useCoverSelection('grid', drawing.narrow)
    return <SeriesGrid {...drawing} state={state} selection={selection} />
  }
  return (
    tiles: readonly library.Tile[],
    narrow?: library.Narrow,
    prefs = PREFS,
  ) => (
    <GateContext value={{ who: READER, signOut: () => undefined }}>
      <BrowsePrefsContext value={prefs}>
        <MemoryRouter>
          <div className="library">
            <main>
              <Grid tiles={tiles} narrow={narrow} />
            </main>
          </div>
        </MemoryRouter>
      </BrowsePrefsContext>
    </GateContext>
  )
})()

async function drawn(): Promise<HTMLElement> {
  let host!: HTMLElement
  await act(async () => {
    host = mount(page(TILES))
  })
  return host
}

/** The series page, holding `VOLUMES` until `oneSeries` answers otherwise. */
async function seriesDrawn(): Promise<HTMLElement> {
  let host!: HTMLElement
  await act(async () => {
    host = mount(
      <GateContext value={{ who: READER, signOut: () => undefined }}>
        <BrowsePrefsContext value={PREFS}>
          <MemoryRouter initialEntries={['/series/7']}>
            <Routes>
              <Route path="/series/:id" element={<Series />} />
            </Routes>
          </MemoryRouter>
        </BrowsePrefsContext>
      </GateContext>,
    )
  })
  await land()
  return host
}

/** How many times each tile's cover was drawn since the count was cleared. */
const drawings = () => {
  const count = new Map<string, number>()
  for (const [props] of vi.mocked(Cover).mock.calls) {
    count.set(props.title, (count.get(props.title) ?? 0) + 1)
  }
  return Object.fromEntries(count)
}

/** The tile titled `title` in the list `host` draws. */
const tile = (host: HTMLElement, title: string) => {
  const found = [
    ...host.querySelectorAll<HTMLElement>('ul.grid > li, ul.volumes > li'),
  ].find((li) => li.querySelector('.title')?.textContent === title)
  if (found === undefined) throw new Error(`no tile ${title}`)
  return found
}

/** The pointer arriving on a tile's link: React's `onMouseEnter` hears `mouseover`. */
const point = async (host: HTMLElement, title: string) => {
  await act(async () => {
    tile(host, title)
      .querySelector('a')
      ?.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }))
  })
  await land()
}

/** Whether `title`'s panel is open, and drawn from its detail once read. */
const panelOf = (host: HTMLElement, title: string) => {
  const text = tile(host, title).querySelector('.tile-panel')?.textContent
  return text == null
    ? 'closed'
    : text.includes('Reading…')
      ? 'reading'
      : 'read'
}

/** The books among `TILES`, which a series page draws as its volumes. */
const VOLUMES = TILES.flatMap((one) => (one.kind === 'book' ? [one.work] : []))

/** The series page's answer, with `works` as its volumes. */
const lamps = (works: library.WorkCard[]) => ({
  series: {
    id: 7,
    title: 'Lamps',
    works: 2,
    editions: 2,
    aligned: 0,
    added: 2,
    unread: 2,
    cover: coverOf('winter-lamp'),
    titles: [{ title: 'Lamps', kind: 'romaji' as const, primary: true }],
  },
  works,
})

const button = (host: HTMLElement, label: string) => {
  const found = host.querySelector<HTMLButtonElement>(
    `button[aria-label="${label}"]`,
  )
  if (found === null) throw new Error(`no button ${label}`)
  return found
}

const pressed = (host: HTMLElement) =>
  [...host.querySelectorAll('button.cover-toggle')].map(
    (toggle) =>
      `${toggle.getAttribute('aria-label')}: ${toggle.getAttribute('aria-pressed')}`,
  )

beforeEach(() => {
  vi.mocked(Cover).mockClear()
  vi.mocked(library.work).mockReset()
  vi.mocked(library.work).mockImplementation(async (slug) => ({
    ...(VOLUMES.find((w) => w.slug === slug) as library.WorkCard),
    series: null,
    alignments: [],
  }))
  vi.mocked(library.oneSeries).mockReset()
  vi.mocked(library.oneSeries).mockResolvedValue(lamps(VOLUMES))
  vi.mocked(library.markCovers).mockReset()
  vi.mocked(library.markCovers).mockResolvedValue(undefined)
})

describe('SeriesGrid, what a change draws again', () => {
  it('draws no cover again when a cover is ticked or cleared in Select mode', async () => {
    const host = await drawn()
    expect(drawings()).toEqual(
      Object.fromEntries(TITLES.map((title) => [title, 1])),
    )
    // Entering Select mode changes every tile: its link becomes a plain box.
    await flush(() => button(host, 'Select Winter Lamp').click())
    expect(host.querySelectorAll('ul.grid a')).toHaveLength(0)
    expect(pressed(host)).toEqual([
      'Middle Series: false',
      'Winter Lamp: true',
      'Autumn Lamp: false',
      'Late Series: false',
    ])

    vi.mocked(Cover).mockClear()
    await flush(() => button(host, 'Late Series').click())
    expect(pressed(host)).toEqual([
      'Middle Series: false',
      'Winter Lamp: true',
      'Autumn Lamp: false',
      'Late Series: true',
    ])
    await flush(() => button(host, 'Autumn Lamp').click())
    await flush(() => button(host, 'Winter Lamp').click())
    expect(pressed(host)).toEqual([
      'Middle Series: false',
      'Winter Lamp: false',
      'Autumn Lamp: true',
      'Late Series: true',
    ])
    expect(drawings()).toEqual({})
  })

  it('draws no cover again when the pointer opens a book’s panel and its detail lands', async () => {
    const host = await drawn()
    vi.mocked(Cover).mockClear()
    await point(host, 'Winter Lamp')
    expect(panelOf(host, 'Winter Lamp')).toBe('read')
    expect(library.work).toHaveBeenCalledTimes(1)
    await point(host, 'Autumn Lamp')
    expect(panelOf(host, 'Winter Lamp')).toBe('closed')
    expect(panelOf(host, 'Autumn Lamp')).toBe('read')
    expect(library.work).toHaveBeenCalledTimes(2)
    expect(drawings()).toEqual({})
  })

  it('draws no volume’s cover again on a series page, for a panel opened or a cover ticked', async () => {
    const host = await seriesDrawn()
    expect(host.querySelectorAll('ul.volumes > li')).toHaveLength(2)

    vi.mocked(Cover).mockClear()
    await point(host, 'Winter Lamp')
    expect(panelOf(host, 'Winter Lamp')).toBe('read')
    await point(host, 'Autumn Lamp')
    expect(panelOf(host, 'Winter Lamp')).toBe('closed')
    expect(panelOf(host, 'Autumn Lamp')).toBe('read')
    expect(drawings()).toEqual({})

    // Entering Select mode closes the panel and changes every tile.
    await flush(() => button(host, 'Select Winter Lamp').click())
    await land()
    expect(pressed(host)).toEqual(['Winter Lamp: true', 'Autumn Lamp: false'])
    vi.mocked(Cover).mockClear()
    await flush(() => button(host, 'Autumn Lamp').click())
    expect(pressed(host)).toEqual(['Winter Lamp: true', 'Autumn Lamp: true'])
    expect(drawings()).toEqual({})
  })

  it('draws a tile again from a new card, keeping focus on its link, and leaves the others', async () => {
    const host = await drawn()
    const link = tile(host, 'Winter Lamp').querySelector('a')
    await flush(() => link?.focus())
    await land()
    vi.mocked(Cover).mockClear()

    const [winter, autumn] = VOLUMES
    const [middle] = TILES.flatMap((one) =>
      one.kind === 'series' ? [one.series] : [],
    )
    const next: library.Tile[] = [
      {
        kind: 'series',
        series: { ...middle, finished: 2, cover: coverOf('new-stack') },
      },
      {
        kind: 'book',
        work: {
          ...winter,
          title: 'Winter Lamp, Relit',
          place: { page: 72, percent: 40 },
          editions: [
            { ...winter.editions[0], cover: coverOf('new-lamp'), book: true },
            { ...winter.editions[0], key: 'en', label: 'en' },
          ],
        },
      },
      {
        kind: 'book',
        work: {
          ...autumn,
          editions: [{ ...autumn.editions[0], missing: 1 }],
        },
      },
      TILES[3],
    ]
    await flush(() => rerender(page(next)))

    expect(Object.keys(drawings())).toEqual([
      'Middle Series',
      'Winter Lamp, Relit',
      'Autumn Lamp',
    ])
    const stack = tile(host, 'Middle Series')
    expect(stack.querySelector('.meta')?.textContent).toBe('3 volumes · 2 read')
    expect(stack.querySelector('img')?.src).toContain(coverOf('new-stack'))
    const lit = tile(host, 'Winter Lamp, Relit')
    expect(lit.querySelector('.meta')?.textContent).toBe('2 editions')
    expect(lit.querySelector('img')?.src).toContain(coverOf('new-lamp'))
    expect(lit.querySelector('.read-line')?.getAttribute('data-read')).toBe(
      '40',
    )
    expect(link?.getAttribute('href')).toBe('/book/winter-lamp')
    expect(lit.querySelector('a')).toBe(link)
    expect(document.activeElement).toBe(link)
    const lost = tile(host, 'Autumn Lamp')
    expect(lost.querySelector('a:not(.get)')).toBeNull()
    expect(lost.querySelector('.tile-unreadable')).not.toBeNull()

    // The narrowing, and then the preferences, reach a tile whose card is
    // the same: one at a time, as either alone must draw it.
    await flush(() => rerender(page(next, { library: 7 })))
    expect(
      tile(host, 'Late Series').querySelector('a')?.getAttribute('href'),
    ).toBe('/series/2?library=7')
    const unread = { ...PREFS, readingProgress: false }
    await flush(() => rerender(page(next, { library: 7 }, unread)))
    expect(
      tile(host, 'Middle Series').querySelector('.meta')?.textContent,
    ).toBe('3 volumes')
    expect(host.querySelector('.read-line')).toBeNull()
  })

  it('draws a book again when its title or its place alone is new, outside Select mode', async () => {
    const host = await drawn()
    const [winter] = VOLUMES
    // The editions stay the array the tile was drawn from, so the edition
    // shown is the same object and only the card can say that it changed.
    const holding = (work: library.WorkCard) =>
      page([TILES[0], { kind: 'book', work }, TILES[2], TILES[3]])

    vi.mocked(Cover).mockClear()
    const renamed = { ...winter, title: 'Winter Lamp, Relit' }
    await flush(() => rerender(holding(renamed)))
    expect(tile(host, 'Winter Lamp, Relit').querySelector('a')).not.toBeNull()
    expect(drawings()).toEqual({ 'Winter Lamp, Relit': 1 })

    vi.mocked(Cover).mockClear()
    await flush(() =>
      rerender(holding({ ...renamed, place: { page: 72, percent: 40 } })),
    )
    expect(
      tile(host, 'Winter Lamp, Relit')
        .querySelector('.read-line')
        ?.getAttribute('data-read'),
    ).toBe('40')
    expect(drawings()).toEqual({ 'Winter Lamp, Relit': 1 })
  })

  it('draws a volume marked read as read, in a link again, once the series is read again', async () => {
    const [winter, autumn] = VOLUMES
    vi.mocked(library.oneSeries).mockResolvedValue(
      lamps([{ ...winter, place: { page: 72, percent: 40 } }, autumn]),
    )
    const host = await seriesDrawn()
    expect(tile(host, 'Winter Lamp').querySelector('.read-line')).not.toBeNull()

    await flush(() => button(host, 'Select Winter Lamp').click())
    await land()
    expect(host.querySelector('ul.volumes a:not(.get)')).toBeNull()
    vi.mocked(library.oneSeries).mockResolvedValue(
      lamps([{ ...winter, unread: false }, autumn]),
    )
    await flush(() =>
      host.querySelector<HTMLButtonElement>('button.select-read')?.click(),
    )
    await land()

    expect(library.markCovers).toHaveBeenCalledTimes(1)
    expect(tile(host, 'Winter Lamp').querySelector('.read-line')).toBeNull()
    expect(
      [...host.querySelectorAll('ul.volumes a:not(.get)')].map((a) =>
        a.getAttribute('href'),
      ),
    ).toEqual(['/read/winter-lamp', '/read/autumn-lamp'])
  })
})
