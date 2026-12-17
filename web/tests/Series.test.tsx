import { Activity, Suspense, act, use } from 'react'
import {
  MemoryRouter,
  type MemoryRouterProps,
  Route,
  Routes,
  useLocation,
  useNavigate,
  useNavigationType,
  useParams,
} from 'react-router'
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from 'vitest'
import type { Me } from '../src/api'
import {
  CUSTOM_COVER_ACCEPT,
  MAX_CUSTOM_COVER_BYTES,
} from '../src/customCovers'
import {
  BrowseControlsContext,
  BrowsePrefsContext,
  browseModule,
} from '../src/browseModule'
import * as copies from '../src/copies'
import { GateContext } from '../src/gate'
import * as library from '../src/library'
import * as matches from '../src/matches'
import * as metadata from '../src/metadata'
import {
  gridRead,
  homeRead,
  invalidateLibraryViews,
  searchRead,
} from '../src/pageReads'
import { Reveals } from '../src/pageSlot'
import { entryOf, type Read, readSet } from '../src/reads'
import { Series } from '../src/Series'
import * as tilePanel from '../src/tilePanel'
import { copyGroupOf } from '../src/volumePanel'
import { deferred, flush, land } from './support/async'
import { emptyDerive } from './support/derive'
import { FirstCommit } from './support/firstCommit'
import { holdOf } from './support/held'
import { press, submit, typeInto } from './support/input'
import { mount, rerender } from './support/mount'
import {
  holdTheClock,
  pass,
  WAIT_DRAWN_AFTER_MS,
  watchDrawn,
} from './support/wait'

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  oneSeries: vi.fn(),
  work: vi.fn(),
  // For the grid, home and search a title save marks stale: read into the
  // store beside the page, never drawn by it.
  grid: vi.fn(),
  home: vi.fn(),
  search: vi.fn(),
}))

// Link focus should exercise the card and panel without importing reader Wasm.
vi.mock('../src/routeChunks', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/routeChunks')>()),
  preloadReaderForPath: vi.fn(),
}))

vi.mock('../src/matches', () => ({
  splitMatch: vi.fn(),
  undoSplit: vi.fn(),
}))

vi.mock('../src/copies', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/copies')>()),
  pickCopy: vi.fn(),
  unpickCopy: vi.fn(),
}))

vi.mock('../src/metadata', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/metadata')>()),
  patchWork: vi.fn(),
}))

// jsdom lays nothing out, so placing the panel reads nothing here: watched
// for when and with what `Series` asks for it.
vi.mock('../src/tilePanel', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/tilePanel')>()),
  layPanel: vi.fn(),
}))

// The volumes' own observer (`useReseat`) has its suite in
// `reseat.hook.test.tsx`; left out here, so a stubbed `ResizeObserver` is
// the open panel's alone.
vi.mock('../src/reseat', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/reseat')>()),
  useReseat: vi.fn(),
}))

/** What `oneSeries` answers: a series page's body. */
type SeriesPage = { series: library.SeriesDetail; works: library.WorkCard[] }

/**
 * The address the server sends for page 0 of `slug`'s `key` edition. Its
 * version is opaque to the client, which hands it back untouched.
 */
const coverOf = (slug: string, key: string) =>
  `/api/works/${slug}/${key}/pages/0/thumb?v=c0ffee-0-1`

const edition = (
  over: Partial<library.EditionCard> = {},
): library.EditionCard => ({
  key: 'raw',
  label: 'Manga (RAW)',
  members: 1,
  pages: 180,
  missing: 0,
  cover: coverOf('gotoubun-v01', over.key ?? 'raw'),
  ...over,
})

const work = (over: Partial<library.WorkCard> = {}): library.WorkCard => ({
  id: 1,
  slug: 'gotoubun-v01',
  title: 'Go-Toubun no Hanayome v01',
  volume: 1,
  aligned: false,
  pages: 180,
  editions: [edition({ cover: coverOf(over.slug ?? 'gotoubun-v01', 'raw') })],
  opens: 'raw',
  unread: true,
  ...over,
})

const who = (over: Partial<Me> = {}): Me => ({
  user_id: 1,
  admin: false,
  can_download: true,
  can_stream: true,
  can_stamp: false,
  ...over,
})

const card = (
  over: Partial<library.SeriesDetail> = {},
): library.SeriesDetail => ({
  id: 7,
  title: 'Go-Toubun no Hanayome',
  works: 3,
  editions: 5,
  aligned: 1,
  added: 3,
  unread: 2,
  cover: coverOf('gotoubun-v01', 'raw'),
  titles: [{ title: 'Go-Toubun no Hanayome', kind: 'romaji', primary: true }],
  ...over,
})

/**
 * Mount at `at`, `/series/7` unless a test names another address, and let the
 * series' read settle: the store calls the
 * mocked `oneSeries` once the progress saves sent before it have settled, so
 * the answer is drawn some microtask turns after the mount.
 *
 * `Series` takes its three switches from `BrowsePrefsContext` rather than as
 * props, so `props` here is layered over `browseModule.defaults` and handed
 * to the provider instead of spread onto the component.
 */
async function settleWith(
  props: SeriesPrefs = {},
  me?: Me,
  at = '/series/7',
): Promise<HTMLElement> {
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(seriesAt(props, me, at))
    await Promise.resolve()
    await Promise.resolve()
  })
  if (!host) throw new Error('nothing mounted')
  return host
}

/** The switches a test lays over `browseModule.defaults`. */
type SeriesPrefs = Partial<
  Pick<
    React.ContextType<typeof BrowsePrefsContext>,
    'layout' | 'editionSelector' | 'panel' | 'alwaysShowAligned'
  >
>

/**
 * What `settleWith` mounts, as a page slot draws it once it has shown its
 * page again from under a reader `reveals` times; `rerender` it with one
 * more to show the page again.
 */
function seriesAt(
  props: SeriesPrefs,
  me: Me | undefined,
  at: string,
  reveals = 0,
) {
  return (
    <Reveals.Provider value={reveals}>
      <BrowsePrefsContext.Provider
        value={{ ...browseModule.defaults, ...props }}
      >
        <GateContext.Provider
          value={me ? { who: me, signOut: () => {} } : undefined}
        >
          <MemoryRouter initialEntries={[at]}>
            <Routes>
              <Route path="/series/:id" element={<Series />} />
              <Route
                path="/read/gotoubun-v01"
                element={<p data-testid="reader">gotoubun-v01</p>}
              />
            </Routes>
          </MemoryRouter>
        </GateContext.Provider>
      </BrowsePrefsContext.Provider>
    </Reveals.Provider>
  )
}

const settle = () => settleWith()

const titles = (host: HTMLElement) =>
  [...host.querySelectorAll('.volumes .title')].map((n) => n.textContent)

/** The page's notices: each alert drawn outside the volumes and their panels. */
const noticesOf = (host: HTMLElement) =>
  [...host.querySelectorAll('[role="alert"]')]
    .filter((alert) => alert.closest('.volumes') === null)
    .map((alert) => alert.textContent)

/**
 * The `index`th tile, its panel opened by its `i`. Checks the panel is
 * drawn first, so a case about what the panel holds cannot pass on a panel
 * that never opened.
 */
async function openTile(host: HTMLElement, index = 0): Promise<Element> {
  const tile = host.querySelectorAll('.volumes > li')[index]
  await act(async () => {
    tile.querySelector<HTMLButtonElement>('.panel-open')?.click()
    await Promise.resolve()
    await Promise.resolve()
  })
  expect(tile.querySelector('.tile-panel .alignment-panel')).not.toBeNull()
  return tile
}

describe('Series, grid layout', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    // Opening a panel fetches the work's detail; a bare `vi.fn()` answers
    // `undefined`, and `reveal`'s `.then` throws on it.
    vi.mocked(library.work).mockResolvedValue({
      ...work(),
      alignments: [],
      series: null,
    })
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work(),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          title: 'Go-Toubun no Hanayome v03',
          volume: 3,
          aligned: true,
        }),
        work({
          id: 3,
          slug: 'gotoubun-v08',
          title: 'Go-Toubun no Hanayome v08',
          volume: 8,
        }),
      ],
    })
  })

  it('series keeps its title and marks works not preview editions', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [work({ id: 42, editions: [edition(), edition({ key: 'en' })] })],
    })
    const fetch = vi.fn().mockResolvedValue(new Response(null, { status: 204 }))
    vi.stubGlobal('fetch', fetch)
    try {
      const host = await settleWith(
        { editionSelector: true, panel: 'off' },
        who(),
        '/series/7?edition=en&library=3',
      )
      expect(host.querySelector('.volumes a[download]')).not.toBeNull()
      const select = host.querySelector<HTMLButtonElement>('.select-entry')
      expect(select).not.toBeNull()
      await act(async () => select?.click())
      expect(host.querySelector('h1')?.textContent).toBe(
        'Go-Toubun no Hanayome',
      )
      expect(host.querySelector('.volumes a')).toBeNull()
      expect(host.querySelector('select')?.value).toBe('en')
      expect(host.querySelector('.volumes img')?.getAttribute('src')).toContain(
        coverOf('gotoubun-v01', 'en'),
      )
      const volume = host.querySelector<HTMLButtonElement>(
        '.volumes button[aria-pressed]',
      )
      expect(volume?.getAttribute('aria-label')).toBe(
        'Go-Toubun no Hanayome v01',
      )
      await act(async () => volume?.click())
      const unread = [...host.querySelectorAll('button')].find(
        (node) => node.textContent === 'Mark as unread',
      )
      await act(async () => unread?.click())
      expect(fetch).toHaveBeenCalledTimes(1)
      const [url, init] = fetch.mock.calls[0]
      expect(url).toBe('/api/library/marks?library=3')
      expect(JSON.parse(init.body)).toEqual({
        action: 'unread',
        works: [42],
        series: [],
      })
    } finally {
      vi.unstubAllGlobals()
    }
  })

  it('table has no Select', async () => {
    const host = await settleWith({ layout: 'table' })
    expect(host.querySelector('table')).not.toBeNull()
    expect(
      [...host.querySelectorAll('button')].map((node) => node.textContent),
    ).not.toContain('Select')
  })

  it('clears the mark refusal and choices when Select is toggled off', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValue(new Response('mark refused', { status: 409 })),
    )
    try {
      const host = await settle()
      const tile = host.querySelector('.volumes li')
      expect(tile).not.toBeNull()
      const select = host.querySelector<HTMLButtonElement>('.select-entry')!
      await act(async () => select.click())
      await act(async () =>
        tile!.querySelector<HTMLButtonElement>('[aria-pressed]')!.click(),
      )
      await act(async () =>
        [...host.querySelectorAll('button')]
          .find((b) => b.textContent === 'Mark as unread')!
          .click(),
      )
      expect(
        host.querySelector('.page-head .select-row [role="alert"]')
          ?.textContent,
      ).toContain('mark refused')
      expect(host.querySelector('.select-entry')).toBe(select)
      await act(async () => select.click())
      expect(host.querySelector('[role="alert"]')).toBeNull()
      expect(host.querySelector('.volumes li')).toBe(tile)
      await act(async () => select.click())
      expect(host.querySelector('.select-count')?.textContent).toBe(
        '0 selected',
      )
      expect(tile!.querySelector('[aria-pressed="true"]')).toBeNull()
    } finally {
      vi.unstubAllGlobals()
    }
  })

  it('asks for the series named in the URL', async () => {
    await settle()
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
  })

  it('asks for what the library the URL names holds of the series — spec §3.6', async () => {
    await settleWith({}, undefined, '/series/7?library=3')
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, 3]])
  })

  it('asks nothing for a library the URL names that is no library id, and says the series is not there', async () => {
    const host = await settleWith({}, undefined, '/series/7?library=01')
    expect(vi.mocked(library.oneSeries)).not.toHaveBeenCalled()
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      '7 is not a series',
    )
    expect(host.querySelector('.volumes')).toBeNull()
  })

  it('names the series and lists its volumes in order', async () => {
    const host = await settle()
    expect(host.querySelector('h1')?.textContent).toBe('Go-Toubun no Hanayome')
    // One heading once loaded: the hidden stand-in is gone.
    expect(host.querySelectorAll('h1')).toHaveLength(1)
    expect(titles(host)).toEqual([
      'Go-Toubun no Hanayome v01',
      'Go-Toubun no Hanayome v03',
      'Go-Toubun no Hanayome v08',
    ])
  })

  it('marks the aligned volume and only the aligned volume', async () => {
    const host = await settle()
    const marks = [...host.querySelectorAll('.volumes li')].map((li) =>
      li.querySelector('.aligned') === null ? '-' : '⇄',
    )
    expect(marks).toEqual(['-', '⇄', '-'])
    // Spec C1 §3 puts the mark *on the cover*, and `styles/library.css` has
    // exactly one rule for it — `.cover-box .aligned` — so outside that box the
    // mark loses its positioning and its chip. `textContent`/presence checks
    // above cannot tell "on the cover" from "moved below the title"; only the
    // ancestor can.
    const alignedLi = [...host.querySelectorAll('.volumes li')].find(
      (li) => li.querySelector('.aligned') !== null,
    )
    expect(alignedLi?.querySelector('.cover-box .aligned')).not.toBeNull()
  })

  /**
   * A volume's tile has no line under its title to say how many editions it
   * has, so its mark carries the count; the mark's title speaks for it.
   */
  it('marks a volume in several editions with the icon and its count, ⇄ taking the place where the volume is aligned, readable or not', async () => {
    const two = (missing = 0) => [
      edition({ missing }),
      edition({ key: 'en', label: 'Manga' }),
    ]
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({ editions: two() }),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          title: 'Go-Toubun no Hanayome v03',
          volume: 3,
          aligned: true,
          editions: two(),
        }),
        work({
          id: 3,
          slug: 'gotoubun-v08',
          title: 'Go-Toubun no Hanayome v08',
          volume: 8,
        }),
        work({
          id: 4,
          slug: 'gotoubun-v09',
          title: 'Go-Toubun no Hanayome v09',
          volume: 9,
          editions: two(2),
        }),
      ],
    })
    const host = await settle()
    const tiles = [...host.querySelectorAll('.volumes > li')]
    // The fixture tells: the last volume draws no link.
    expect(
      tiles.map((li) => li.querySelector('.tile-unreadable') !== null),
    ).toEqual([false, false, false, true])
    expect(
      tiles.map((li) =>
        [
          ...li.querySelectorAll(
            '.cover-box > .aligned, .cover-box > .multi-edition',
          ),
        ].map((mark) =>
          mark.classList.contains('aligned')
            ? { aligned: mark.textContent }
            : {
                editions: mark.getAttribute('title'),
                icon: mark.querySelector(':scope > .sheets') !== null,
                count: mark.textContent,
                unspoken: [
                  ...mark.querySelectorAll('[aria-hidden="true"]'),
                ].map((part) => part.textContent),
              },
        ),
      ),
    ).toEqual([
      [{ editions: '2 editions', icon: true, count: ' 2', unspoken: [' 2'] }],
      [{ aligned: '⇄' }],
      [],
      [{ editions: '2 editions', icon: true, count: ' 2', unspoken: [' 2'] }],
    ])
  })

  it('links each volume into the reader by its slug', async () => {
    const host = await settle()
    const hrefs = [...host.querySelectorAll('.volumes a')].map((a) =>
      a.getAttribute('href'),
    )
    expect(hrefs).toEqual([
      '/read/gotoubun-v01',
      '/read/gotoubun-v03',
      '/read/gotoubun-v08',
    ])
  })

  it('draws each volume cover from its own edition rather than the series cover', async () => {
    const host = await settle()
    expect(
      [...host.querySelectorAll('.volumes li')].map((li) =>
        li.querySelector('img')?.getAttribute('src'),
      ),
    ).toEqual([
      '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
      '/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
      '/api/works/gotoubun-v08/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
    ])
  })

  it('says so when the series cannot be read', async () => {
    vi.mocked(library.oneSeries).mockRejectedValue(
      new Error('/api/library/series/7: 404'),
    )
    const host = await settle()
    expect(host.querySelector('[role="alert"]')?.textContent).toContain('404')
    expect(host.querySelector('.volumes')).toBeNull()
  })

  it('has a heading for a screen reader when the series cannot be shown — O163', async () => {
    vi.mocked(library.oneSeries).mockRejectedValue(
      new Error('/api/library/series/7: 404'),
    )
    const host = await settle()
    expect(host.querySelector('[role="alert"]')?.textContent).toContain('404')
    expect(
      [...host.querySelectorAll('h1')].map((h) => [h.textContent, h.className]),
    ).toEqual([['Series', 'visually-hidden']])
  })

  it('has that heading while the series is still loading — O163', async () => {
    // Never answers: the state every visit passes through, held still.
    vi.mocked(library.oneSeries).mockReturnValue(new Promise(() => {}))
    const host = await settle()
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(
      [...host.querySelectorAll('h1')].map((h) => [h.textContent, h.className]),
    ).toEqual([['Series', 'visually-hidden']])
  })

  it('does not fetch when the URL carries something that is not a number', async () => {
    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(
        <MemoryRouter initialEntries={['/series/not-a-number']}>
          <Routes>
            <Route path="/series/:id" element={<Series />} />
          </Routes>
        </MemoryRouter>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(vi.mocked(library.oneSeries)).not.toHaveBeenCalled()
    expect(host?.querySelector('[role="alert"]')?.textContent).toContain(
      'not-a-number',
    )
    // Not a series, and still a screen with a heading (O163).
    expect(
      [...(host?.querySelectorAll('h1') ?? [])].map((h) => [
        h.textContent,
        h.className,
      ]),
    ).toEqual([['Series', 'visually-hidden']])
  })

  it('does not fetch when the URL carries an id past Number.MAX_SAFE_INTEGER', async () => {
    // All digits, so `/^\d+$/` alone would let it through — but `Number` on
    // something this long either rounds to a different, wrong-but-plausible
    // id or loses integer shape entirely (see `Series.tsx`'s doc comment on
    // `seriesId`). Either way it must take the same "is not a series" path
    // the non-numeric case above does, rather than fetch a wrong id.
    const tooBig = '9007199254740993'
    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(
        <MemoryRouter initialEntries={[`/series/${tooBig}`]}>
          <Routes>
            <Route path="/series/:id" element={<Series />} />
          </Routes>
        </MemoryRouter>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(vi.mocked(library.oneSeries)).not.toHaveBeenCalled()
    expect(host?.querySelector('[role="alert"]')?.textContent).toContain(tooBig)
  })

  it('draws no download on a tile in button mode, and one at the foot of its open panel', async () => {
    const host = await settleWith({ panel: 'button' }, who())
    const tiles = [...host.querySelectorAll('.volumes > li')]
    expect(tiles).toHaveLength(3)
    expect(
      tiles.map((li) => li.querySelector(':scope > .tile-body > a.get')),
    ).toEqual([null, null, null])
    await openTile(host, 1)
    expect(
      tiles.map((li) => li.querySelectorAll('.tile-panel a.get').length),
    ).toEqual([0, 1, 0])
    const get = tiles[1].querySelector('.tile-panel')?.lastElementChild
    expect(get?.matches('a.get')).toBe(true)
    expect(get?.textContent).toBe('↓ Download')
    expect(get?.getAttribute('href')).toBe(
      '/api/works/gotoubun-v03/raw/download',
    )
    // Bare, with no value. The server's `Content-Disposition` carries an
    // ASCII `filename=` and an RFC 6266 `filename*=`, and a value here would
    // override both with a guess made in the browser.
    expect(get?.getAttribute('download')).toBe('')
    expect(get?.getAttribute('aria-label')).toBe(
      'download Go-Toubun no Hanayome v03 — Manga (RAW)',
    )
  })

  it.each(['off', 'on-select'] as const)(
    'puts the download on the cover’s corner, one per tile, in %s mode',
    async (panel) => {
      const host = await settleWith({ panel }, who())
      const tiles = [...host.querySelectorAll('.volumes > li')]
      expect(
        tiles.map((li) => {
          const get = li.querySelector(':scope > .tile-body > a.get')
          return [
            get?.getAttribute('href'),
            get?.textContent,
            get?.getAttribute('download'),
            get?.getAttribute('aria-label'),
          ]
        }),
      ).toEqual([
        [
          '/api/works/gotoubun-v01/raw/download',
          '↓',
          '',
          'download Go-Toubun no Hanayome v01 — Manga (RAW)',
        ],
        [
          '/api/works/gotoubun-v03/raw/download',
          '↓',
          '',
          'download Go-Toubun no Hanayome v03 — Manga (RAW)',
        ],
        [
          '/api/works/gotoubun-v08/raw/download',
          '↓',
          '',
          'download Go-Toubun no Hanayome v08 — Manga (RAW)',
        ],
      ])
      expect(host.querySelectorAll('.volumes a.get')).toHaveLength(3)
      expect(host.querySelector('.panel-open')).toBeNull()
      if (panel === 'on-select') {
        await act(async () => {
          tiles[1]
            .querySelector('a')
            ?.dispatchEvent(new FocusEvent('focusin', { bubbles: true }))
          await Promise.resolve()
          await Promise.resolve()
        })
        expect(
          tiles[1].querySelector('.tile-panel .alignment-panel'),
        ).not.toBeNull()
        expect(tiles[1].querySelector('.tile-panel a.get')).toBeNull()
        expect(host.querySelectorAll('.volumes a.get')).toHaveLength(3)
      }
    },
  )

  it.each(['off', 'button'] as const)(
    'keeps the download anchor outside the tile link, not nested in it, in %s mode',
    async (panel) => {
      const host = await settleWith({ panel }, who())
      const tile =
        panel === 'button'
          ? await openTile(host)
          : host.querySelectorAll('.volumes > li')[0]
      const get = tile.querySelector('a.get')
      expect(get).not.toBeNull()
      // A nested anchor is invalid HTML and browsers reparent it, which a
      // snapshot would render identically — so this is asserted structurally.
      // The tile's own `<Link>` is the anchor holding `.cover-box`.
      const tileLink = tile.querySelector('a:has(.cover-box)')
      expect(tileLink).not.toBeNull()
      expect(tileLink?.contains(get)).toBe(false)
    },
  )

  it.each(['button', 'off', 'on-select'] as const)(
    'shows no download at all when the account may not download, in %s mode',
    async (panel) => {
      const host = await settleWith({ panel }, who({ can_download: false }))
      if (panel === 'button') await openTile(host)
      expect(host.querySelectorAll('.volumes a.get')).toHaveLength(0)
    },
  )

  it.each(['button', 'off', 'on-select'] as const)(
    'shows no download when no gate sits above the screen, in %s mode',
    async (panel) => {
      // `useGate()` is `undefined` here, and `gate.ts` says the safe reading of
      // that is "no account known" rather than a permissive one.
      const host = await settleWith({ panel })
      if (panel === 'button') await openTile(host)
      expect(host.querySelectorAll('.volumes a.get')).toHaveLength(0)
    },
  )

  it('names each i “details for” its volume', async () => {
    const host = await settleWith({ panel: 'button' }, who())
    expect(
      [...host.querySelectorAll('.volumes > li')].map((li) =>
        li.querySelector('.panel-open')?.getAttribute('aria-label'),
      ),
    ).toEqual([
      'details for Go-Toubun no Hanayome v01',
      'details for Go-Toubun no Hanayome v03',
      'details for Go-Toubun no Hanayome v08',
    ])
  })

  it('names its tab after the series, once it has loaded — O173', async () => {
    document.title = 'stale'
    await settle()
    expect(document.title).toBe('Go-Toubun no Hanayome — taiyaku')
  })
})

describe('Series, the first screen of covers', () => {
  const sizes = new Map<string, PropertyDescriptor | undefined>()
  beforeEach(() => {
    for (const [name, value] of [
      ['innerWidth', 1024],
      ['innerHeight', 768],
    ] as const) {
      sizes.set(name, Object.getOwnPropertyDescriptor(window, name))
      Object.defineProperty(window, name, { configurable: true, value })
    }
  })
  afterEach(() => {
    for (const [name, descriptor] of sizes) {
      if (descriptor) Object.defineProperty(window, name, descriptor)
      else Reflect.deleteProperty(window, name)
    }
    sizes.clear()
  })

  it('loads the first screen of volume covers at once and the rest lazily', async () => {
    const slug = (i: number) => `gotoubun-v${String(i + 1).padStart(2, '0')}`
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: Array.from({ length: 30 }, (_, i) =>
        work({
          id: i + 1,
          slug: slug(i),
          title: `Go-Toubun no Hanayome v${String(i + 1).padStart(2, '0')}`,
          volume: i + 1,
          // The third volume has lost its files: the tile with no link draws
          // its cover too, and on the first screen.
          ...(i === 2 && {
            editions: [edition({ missing: 2, cover: coverOf(slug(i), 'raw') })],
          }),
        }),
      ),
    })
    const host = await settle()
    const covers = [...host.querySelectorAll('.volumes img')]
    expect(covers).toHaveLength(30)
    expect(
      covers.map((img, i) => [i, img.closest('.tile-unreadable') !== null]),
    ).toEqual(covers.map((_, i) => [i, i === 2]))
    covers.forEach((img, i) => {
      expect([i, img.getAttribute('loading')]).toEqual([
        i,
        i < 28 ? 'eager' : 'lazy',
      ])
    })
  })
})

/**
 * O62's guard (`unreadable`, spec C1 §8) applies in the grid too, not only in
 * `Table`: `browseModule.ts` makes `layout: 'grid'` the **default**, and
 * `settle()`/`settleWith({})` below pass nothing, so these cases run the
 * shipped defaults. Without the guard a reader would meet an unguarded
 * `<Link to={/read/${w.slug}}>` and an unguarded per-edition download here.
 */
describe('Series, grid layout — the reader link and download withheld', () => {
  it('withholds the reader link for a volume whose every edition has lost its files', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({
          editions: [
            edition({ key: 'raw', missing: 3 }),
            edition({ key: 'en', missing: 1 }),
          ],
        }),
      ],
    })
    const host = await settle()
    expect(host.querySelector('.volumes a[href^="/read/"]')).toBeNull()
    // Still named, and still says why — same rule `Table` already follows.
    expect(host.querySelector('.volumes .title')?.textContent).toBe(
      'Go-Toubun no Hanayome v01',
    )
    expect(host.querySelector('.volumes .unreadable')?.textContent).toBeTruthy()
  })

  it('keeps the reader link when the edition it opens is the intact one', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({
          opens: 'en',
          editions: [
            edition({ key: 'raw', missing: 3 }),
            edition({ key: 'en', missing: 0 }),
          ],
        }),
      ],
    })
    const host = await settle()
    expect(
      host.querySelector('.volumes a[href="/read/gotoubun-v01"]'),
    ).not.toBeNull()
    expect(host.querySelector('.volumes .unreadable')).toBeNull()
  })

  it.each(['button', 'off'] as const)(
    'withholds the per-tile download for the edition it would show, when that edition has lost its files, even though the volume itself stays readable, in %s mode',
    async (panel) => {
      vi.mocked(library.work).mockResolvedValue({
        ...work(),
        alignments: [],
        series: null,
      })
      vi.mocked(library.oneSeries).mockResolvedValue({
        series: card(),
        works: [
          work({
            // **`opens: 'en'` is what keeps this test about the download.**
            // `chosen === 'all'` shows `editions[0]` — the broken one — while
            // the volume itself opens `en` and stays readable. Downloading
            // files that are not on disk is not an offer this screen should
            // make, independent of whether the volume opens; leaving `opens`
            // at the broken edition would withhold the reader link too and the
            // test could no longer tell the two guards apart.
            opens: 'en',
            editions: [
              edition({ key: 'raw', missing: 2 }),
              edition({ key: 'en', missing: 0 }),
            ],
          }),
        ],
      })
      const host = await settleWith({ panel }, who())
      expect(
        host.querySelector('.volumes a[href="/read/gotoubun-v01"]'),
      ).not.toBeNull()
      if (panel === 'button') await openTile(host)
      expect(host.querySelector('.volumes a.get')).toBeNull()
    },
  )
})

describe('Series, the work-level editor', () => {
  /**
   * C3 §5: "contextual, from the thing being corrected" — a volume's detail
   * panel edits work-level fields, and there is no separate metadata screen
   * to navigate to. So the editor belongs where the panel already opens, and
   * nowhere else.
   */
  it('offers the editor inside an open panel, for an administrator', async () => {
    // Opening the panel fetches the work's detail; without this the mock
    // answers `undefined` and `reveal`'s `.then` throws an uncaught
    // TypeError. Vitest still reports the test itself as passing and fails
    // the run.
    vi.mocked(library.work).mockResolvedValue({
      ...work(),
      alignments: [],
      series: null,
    })
    const host = await settleWith({ panel: 'button' }, who({ admin: true }))
    expect(host.querySelector('.metadata-editor')).toBeNull()
    const open = host.querySelector<HTMLButtonElement>('.panel-open')
    await act(async () => {
      open?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(host.querySelector('.metadata-editor')).not.toBeNull()
    expect(
      host.querySelector<HTMLTextAreaElement>(
        '.metadata-editor textarea[name="title"]',
      )?.value,
    ).toBe('Go-Toubun no Hanayome v01')
  })

  it('offers it to nobody else, because every PATCH route is admin-only', async () => {
    // A control that answers 403 is worse than no control: it invites the
    // correction and then refuses it. The routes are admin-gated in
    // `routes.rs`, so the affordance has to be too.
    vi.mocked(library.work).mockResolvedValue({
      ...work(),
      alignments: [],
      series: null,
    })
    const host = await settleWith({ panel: 'button' }, who({ admin: false }))
    const open = host.querySelector<HTMLButtonElement>('.panel-open')
    await act(async () => {
      open?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(host.querySelector('.alignment-panel')).not.toBeNull()
    expect(host.querySelector('.metadata-editor')).toBeNull()
  })

  /**
   * C3 §7 / design doc §1.1: `can_stamp` is the one capability O86 does not
   * fold into `admin`, so the stamp section inside the editor has to be gated
   * on the column alone. These two are the case the column exists for and its
   * mirror — an administrator is necessary (the describe block above already
   * covers "no editor at all" without it) but not sufficient.
   */
  it('offers the ComicInfo stamp section to an administrator who holds can_stamp', async () => {
    vi.mocked(library.work).mockResolvedValue({
      ...work(),
      alignments: [],
      series: null,
    })
    const host = await settleWith(
      { panel: 'button' },
      who({ admin: true, can_stamp: true }),
    )
    const open = host.querySelector<HTMLButtonElement>('.panel-open')
    await act(async () => {
      open?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(host.querySelector('.metadata-editor')).not.toBeNull()
    expect(host.querySelector('.stamp-comicinfo')).not.toBeNull()
  })

  it('withholds the ComicInfo stamp section from an administrator who does not hold can_stamp', async () => {
    vi.mocked(library.work).mockResolvedValue({
      ...work(),
      alignments: [],
      series: null,
    })
    const host = await settleWith(
      { panel: 'button' },
      who({ admin: true, can_stamp: false }),
    )
    const open = host.querySelector<HTMLButtonElement>('.panel-open')
    await act(async () => {
      open?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    // The editor itself is still offered — this is about the one section
    // inside it, not the admin gate the two tests above already cover.
    expect(host.querySelector('.metadata-editor')).not.toBeNull()
    expect(host.querySelector('.stamp-comicinfo')).toBeNull()
  })

  /**
   * **A title saved marks the Library views stale** (spec
   * `2026-10-28-loading-library-design.md` §6.4): the series page drawing the
   * work reads its series again at once, and the grid, home and search kept
   * beside it are marked, to be read on their next arrival. Only once the save
   * has answered, and only when it has succeeded, whether or not it reached the
   * library's documents: a read sent before would answer with the title from
   * before the save.
   */
  describe('a title saved', () => {
    const renamed = 'Go-Toubun no Hanayome, volume 1'
    const saved = (persisted: boolean): metadata.PatchResult => ({
      taiyaku_library: 1,
      updated: '2026-10-28T00:00:00Z',
      title: renamed,
      persisted,
      ...(persisted ? {} : { why: ['read-only file system'] }),
    })

    /** The other Library views' reads, kept in the store beside the page. */
    const views = (): Read<unknown>[] => [
      gridRead(undefined),
      homeRead(undefined),
      searchRead('gotoubun', undefined),
    ]
    /** Each kept view's address, and whether it is marked stale. */
    const marked = () => views().map((r) => [r.address, entryOf(r)?.stale])
    const allMarked = (stale: boolean) => views().map((r) => [r.address, stale])

    beforeEach(() => {
      vi.clearAllMocks()
      vi.mocked(library.work).mockResolvedValue({
        ...work(),
        alignments: [],
        series: null,
      })
      vi.mocked(library.grid).mockResolvedValue({ series: [], unfiled: [] })
      vi.mocked(library.home).mockResolvedValue({
        continuing: [],
        added: [],
        read: [],
      })
      vi.mocked(library.search).mockResolvedValue({
        series: [],
        unfiled: [],
        query: 'gotoubun',
      })
      // Reset, not only cleared: a once-answer a case left unused would
      // otherwise answer the next case's first call.
      vi.mocked(metadata.patchWork).mockReset()
      vi.mocked(library.oneSeries).mockReset()
      vi.mocked(library.oneSeries).mockResolvedValue({
        series: card(),
        works: [work()],
      })
    })

    /**
     * The page with the first volume's panel open and a title typed into its
     * editor, the other views read into the store beside it, and every mock's
     * calls cleared.
     */
    const editing = async () => {
      await readSet(views())
      expect(marked()).toEqual(allMarked(false))
      const host = await settleWith({ panel: 'button' }, who({ admin: true }))
      await flush(() => {
        host.querySelector<HTMLButtonElement>('.panel-open')?.click()
      })
      const box = host.querySelector<HTMLTextAreaElement>(
        '.metadata-editor textarea[name="title"]',
      )
      if (!box) throw new Error('no title box')
      await typeInto(box, renamed)
      vi.mocked(library.oneSeries).mockClear()
      vi.mocked(library.grid).mockClear()
      vi.mocked(library.home).mockClear()
      vi.mocked(library.search).mockClear()
      return host
    }

    /** Every alert drawn, by its words. */
    const alerts = (host: HTMLElement) =>
      [...host.querySelectorAll('[role="alert"]')].map((a) => a.textContent)

    const form = (host: HTMLElement) => {
      const found = host.querySelector('.metadata-editor')
      if (!found) throw new Error('no editor')
      return found
    }

    it('reads the series again once and marks the other views stale once the save answers, not before', async () => {
      const save = deferred<metadata.PatchResult>()
      vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
      const host = await editing()
      await submit(form(host))
      await flush()
      expect(vi.mocked(metadata.patchWork).mock.calls).toEqual([
        ['gotoubun-v01', { title: renamed }],
      ])
      expect(vi.mocked(library.oneSeries).mock.calls).toEqual([])
      expect(marked()).toEqual(allMarked(false))

      vi.mocked(library.oneSeries).mockResolvedValue({
        series: card(),
        works: [work({ title: renamed })],
      })
      await flush(() => save.resolve(saved(true)))
      await flush()
      await flush()
      expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
      expect(
        host.querySelector('.volumes a[href="/read/gotoubun-v01"] .title')
          ?.textContent,
      ).toBe(renamed)
      expect(marked()).toEqual(allMarked(true))
      // Marked, not read: nothing draws them.
      expect(vi.mocked(library.grid).mock.calls).toEqual([])
      expect(vi.mocked(library.home).mock.calls).toEqual([])
      expect(vi.mocked(library.search).mock.calls).toEqual([])
    })

    it('reads the series again and marks the other views when the save answers that it did not reach the library’s documents', async () => {
      vi.mocked(metadata.patchWork).mockResolvedValueOnce(saved(false))
      const host = await editing()
      // The re-read's answer, set after the page drew the title the field
      // is mounted with: a title equal to that one is not sent.
      vi.mocked(library.oneSeries).mockResolvedValue({
        series: card(),
        works: [work({ title: renamed })],
      })
      await submit(form(host))
      await flush()
      await flush()
      expect(vi.mocked(metadata.patchWork).mock.calls).toEqual([
        ['gotoubun-v01', { title: renamed }],
      ])
      expect(host.querySelector('.metadata-editor .unwritten')).not.toBeNull()
      expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
      expect(
        host.querySelector('.volumes a[href="/read/gotoubun-v01"] .title')
          ?.textContent,
      ).toBe(renamed)
      expect(marked()).toEqual(allMarked(true))
    })

    it('keeps the series it drew, and the editor open, beside the alert when the re-read after a save fails', async () => {
      vi.mocked(metadata.patchWork).mockResolvedValueOnce(saved(true))
      const host = await editing()
      expect(alerts(host)).toEqual([])
      vi.mocked(library.oneSeries).mockRejectedValueOnce(
        new Error('/api/library/series/7: 500'),
      )
      await submit(form(host))
      await flush()
      await flush()
      expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
      expect(alerts(host)).toEqual(['/api/library/series/7: 500'])
      expect(host.querySelector('h1')?.textContent).toBe(
        'Go-Toubun no Hanayome',
      )
      expect(
        host.querySelector('.volumes a[href="/read/gotoubun-v01"] .title')
          ?.textContent,
      ).toBe('Go-Toubun no Hanayome v01')
      expect(
        host.querySelector<HTMLTextAreaElement>(
          '.metadata-editor textarea[name="title"]',
        )?.value,
      ).toBe(renamed)
    })

    it('reads nothing again and marks nothing when the save fails', async () => {
      vi.mocked(metadata.patchWork).mockRejectedValueOnce(
        new Error('/api/library/works/gotoubun-v01: 500'),
      )
      const host = await editing()
      await submit(form(host))
      await flush()
      await flush()
      expect(vi.mocked(metadata.patchWork)).toHaveBeenCalledTimes(1)
      expect(host.querySelector('p.failure')?.textContent).toBe(
        '/api/library/works/gotoubun-v01: 500',
      )
      expect(vi.mocked(library.oneSeries).mock.calls).toEqual([])
      expect(marked()).toEqual(allMarked(false))
    })
  })
})

describe('Series, table layout', () => {
  beforeEach(() => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({
          editions: [
            edition({ key: 'raw', label: 'Manga (RAW)', pages: 180 }),
            edition({ key: 'en', label: 'Manga', pages: 178 }),
          ],
        }),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          title: 'Go-Toubun no Hanayome v03',
          volume: 3,
          aligned: true,
          // Deliberately not 'Manga (RAW)': real edition labels are
          // generated per volume from member filenames, so two volumes
          // sharing the `raw` key routinely disagree on the label (a real
          // one: `Go-Toubun no Hanayome - Fan Translated - c000.cbz + 6
          // more`). A fixture where every volume agreed on the label could
          // not tell first-seen from last-seen apart — see the "takes the
          // column label from the first volume" test below.
          editions: [
            edition({
              key: 'raw',
              label: 'Go-Toubun no Hanayome v03 (RAW) [c024-036].cbz + 11 more',
              pages: 190,
            }),
          ],
        }),
      ],
    })
  })

  it('gives every edition in the series a column, in first-seen order', async () => {
    const host = await settleWith({ layout: 'table' })
    const heads = [...host.querySelectorAll('.editions thead th')].map(
      (th) => th.textContent,
    )
    expect(heads).toEqual(['Volume', 'Manga (RAW)', 'Manga'])
  })

  it('takes a shared edition’s column label from the first volume that mentions it, not the last', async () => {
    // `editionColumns`'s own doc comment: a `WorkCard` carries only the
    // editions its caller may see, so a grant can hide an edition from
    // volume 1 and not from volume 3 — the first volume to *mention* a key
    // is not always volume 1. That makes first-seen-wins a deliberate
    // choice, not an accident of iteration order, and it needs to survive
    // someone "simplifying" the `Map` in `editionColumns` to an
    // unconditional `.set()` (last-seen-wins) without noticing the key
    // order is unchanged. It matters in practice, not just in theory: real
    // edition labels are generated per volume from member filenames, so two
    // volumes sharing an edition key routinely disagree on the label — this
    // fixture's v01 and v03 both carry `raw`, with different labels, for
    // exactly that reason.
    const host = await settleWith({ layout: 'table' })
    const heads = [...host.querySelectorAll('.editions thead th')]
    // Column order (`raw` before `en`) is also first-seen, but that is
    // covered by the test above; this one only cares about the label in
    // whichever column `raw` lands in.
    const rawHeader = heads[1]
    expect(rawHeader?.textContent).toBe('Manga (RAW)')
    expect(rawHeader?.textContent).not.toBe(
      'Go-Toubun no Hanayome v03 (RAW) [c024-036].cbz + 11 more',
    )
  })

  it('shows the page count where a volume has that edition', async () => {
    const host = await settleWith({ layout: 'table' })
    const firstRow = host.querySelectorAll('.editions tbody tr')[0]
    const cells = [...(firstRow?.querySelectorAll('td') ?? [])].map(
      (td) => td.textContent,
    )
    expect(cells).toEqual(['Go-Toubun no Hanayome v01', '180', '178'])
  })

  it('marks a missing edition rather than leaving the cell blank', async () => {
    const host = await settleWith({ layout: 'table' })
    const secondRow = host.querySelectorAll('.editions tbody tr')[1]
    const missing = secondRow?.querySelectorAll('td')[2]
    expect(missing?.classList.contains('missing')).toBe(true)
    expect(missing?.textContent).toBe('—')
    // A dash alone is not a label. §9's rule: what a sighted reader infers
    // from a dashed cell, a screen reader has to be told.
    expect(missing?.getAttribute('aria-label')).toBe('no Manga edition')
  })

  it('still links each volume into the reader', async () => {
    const host = await settleWith({ layout: 'table' })
    const hrefs = [...host.querySelectorAll('.editions a')].map((a) =>
      a.getAttribute('href'),
    )
    expect(hrefs).toEqual(['/read/gotoubun-v01', '/read/gotoubun-v03'])
  })

  it('marks the aligned volume here too — the mark is the page, not the layout', async () => {
    const host = await settleWith({ layout: 'table' })
    const marked = [...host.querySelectorAll('.editions tbody tr')].map(
      (tr) => tr.querySelector('.aligned') !== null,
    )
    expect(marked).toEqual([false, true])
  })

  /**
   * A row has a page count in a column per edition, which says what the
   * editions mark would, so the table draws ⇄ alone.
   */
  it('draws no editions mark in a row', async () => {
    const host = await settleWith({ layout: 'table' })
    const rows = [...host.querySelectorAll('.editions tbody tr')]
    // The fixture tells: the first volume is in two editions and not aligned.
    expect(
      rows.map((tr) => ({
        pages: tr.querySelectorAll('td.pages').length,
        aligned: tr.querySelector('.aligned') !== null,
      })),
    ).toEqual([
      { pages: 2, aligned: false },
      { pages: 1, aligned: true },
    ])
    expect(
      rows.map((tr) => tr.querySelector('.multi-edition') !== null),
    ).toEqual([false, false])
  })

  it('draws no grid when it is drawing a table', async () => {
    const host = await settleWith({ layout: 'table' })
    expect(host.querySelector('.volumes')).toBeNull()
    expect(host.querySelector('.editions')).not.toBeNull()
  })

  /**
   * The selector is hidden under the table layout: `Table` takes no `chosen`,
   * so a selector drawn there would govern nothing. `editionSelector: true`
   * and `panel: 'button'` are `browseModule.defaults` already, so this needs
   * no override beyond `layout`.
   */
  it('hides the edition selector and the alignment button, since the table already answers what they ask', async () => {
    const host = await settleWith({ layout: 'table' })
    expect(host.querySelector('.edition-selector')).toBeNull()
    expect(host.querySelector('.panel-open')).toBeNull()
  })

  /**
   * O62, and spec C1 §8's last empty state: a work whose members are gone
   * from disk must be *shown as unreadable rather than offered and then
   * failing at the first page*. The treatment that closes the trap is
   * withholding the link — a badge beside a live link still sends a reader
   * into a page that cannot load.
   */
  it('does not offer a download for an edition whose files have left the disk', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({
          editions: [
            edition({
              key: 'raw',
              label: 'Manga (RAW)',
              pages: 180,
              missing: 2,
            }),
            edition({ key: 'en', label: 'Manga', pages: 178 }),
          ],
        }),
      ],
    })
    const host = await settleWith({ layout: 'table' }, who())
    const cells = [
      ...(host
        .querySelectorAll('.editions tbody tr')[0]
        ?.querySelectorAll('td') ?? []),
    ]
    const gone = cells[1]
    const held = cells[2]
    expect(gone?.getAttribute('data-unreadable')).toBe('true')
    expect(gone?.querySelector('a')).toBeNull()
    expect(gone?.getAttribute('aria-label')).toContain('2')
    // The intact edition beside it is untouched, so this is the missing
    // count doing the work rather than the whole row being suppressed.
    expect(held?.getAttribute('data-unreadable')).toBeNull()
    expect(held?.querySelector('a')).not.toBeNull()
  })

  it('does not link a volume into the reader when every edition it holds is gone', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({
          editions: [
            edition({
              key: 'raw',
              label: 'Manga (RAW)',
              pages: 180,
              missing: 1,
            }),
            edition({ key: 'en', label: 'Manga', pages: 178, missing: 3 }),
          ],
        }),
      ],
    })
    const host = await settleWith({ layout: 'table' }, who())
    const first = host.querySelectorAll('.editions tbody tr')[0]
    expect(first?.querySelector('a[href^="/read/"]')).toBeNull()
    // Still named, and still says why — withholding the link must not
    // withhold the volume itself, which would read as a library that has
    // lost the work rather than one that cannot open it.
    expect(first?.textContent).toContain('Go-Toubun no Hanayome v01')
    expect(first?.querySelector('.unreadable')?.textContent).toBeTruthy()
  })

  it('makes each held edition’s page count a download link', async () => {
    const host = await settleWith({ layout: 'table' }, who())
    const cell = host.querySelector<HTMLAnchorElement>(
      'table.editions tbody tr td a.get',
    )
    expect(cell).not.toBeNull()
    expect(cell?.getAttribute('href')).toBe(
      '/api/works/gotoubun-v01/raw/download',
    )
    expect(cell?.textContent).toBe('180')
    expect(cell?.getAttribute('download')).toBe('')
    // `aria-label` *replaces* the element's content for the accessible name,
    // and this cell holds nothing but the anchor — so the count has to be in
    // the label too, or a screen reader stops announcing the one fact the
    // cell exists to carry.
    expect(cell?.getAttribute('aria-label')).toContain('180 pages')
  })

  it('leaves a missing edition’s cell as plain text', async () => {
    const host = await settleWith({ layout: 'table' }, who())
    const missing = host.querySelector('table.editions td.missing')
    expect(missing).not.toBeNull()
    expect(missing?.querySelector('a')).toBeNull()
    expect(missing?.textContent).toBe('—')
  })

  it('renders page counts as plain text when the account may not download', async () => {
    const host = await settleWith(
      { layout: 'table' },
      who({ can_download: false }),
    )
    expect(host.querySelectorAll('table.editions a.get')).toHaveLength(0)
    // The number is still there — only the link is gone.
    const cells = [...host.querySelectorAll('table.editions tbody td')]
    expect(cells.some((c) => c.textContent === '180')).toBe(true)
  })

  it('sits in a box of its own that scrolls sideways, so the page never does', async () => {
    const host = await settleWith({ layout: 'table' })
    expect(host.querySelector('.table-scroll > table.editions')).not.toBeNull()
  })

  it('marks the page counts, and only them, for the figures face', async () => {
    const host = await settleWith({ layout: 'table' })
    const marked = [...host.querySelectorAll('.editions tbody tr')].map((row) =>
      [...row.querySelectorAll('td')].map((td) =>
        td.classList.contains('pages'),
      ),
    )
    // The second volume has no `en` edition: its third cell is the dash.
    expect(marked).toEqual([
      [false, true, true],
      [false, true, false],
    ])
  })
})

describe('Series, the edition selector', () => {
  beforeEach(() => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({
          editions: [
            edition({ key: 'raw', label: 'Manga (RAW)', pages: 180 }),
            edition({ key: 'en', label: 'Manga', pages: 178 }),
          ],
        }),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          title: 'Go-Toubun no Hanayome v03',
          volume: 3,
          editions: [
            edition({
              key: 'raw',
              label: 'Manga (RAW)',
              pages: 190,
              cover: coverOf('gotoubun-v03', 'raw'),
            }),
          ],
        }),
      ],
    })
  })

  it('offers every edition in the series, plus all of them', async () => {
    const host = await settleWith({ editionSelector: true })
    const options = [...host.querySelectorAll('.edition-selector option')].map(
      (o) => o.textContent,
    )
    expect(options).toEqual(['All editions', 'Manga (RAW)', 'Manga'])
  })

  it('is absent when it is switched off', async () => {
    const host = await settleWith({ editionSelector: false })
    expect(host.querySelector('.edition-selector')).toBeNull()
  })

  it('draws each volume from the cover address of the edition it shows, and redraws it when another is chosen', async () => {
    const host = await settleWith({ editionSelector: true })
    const covers = () =>
      [...host.querySelectorAll('.volumes li')].map((li) =>
        li.querySelector('img')?.getAttribute('src'),
      )
    expect(covers()).toEqual([
      '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
      '/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
    ])
    const select = host.querySelector('select') as HTMLSelectElement
    act(() => {
      select.value = 'en'
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(covers()).toEqual([
      '/api/works/gotoubun-v01/en/pages/0/thumb?v=c0ffee-0-1&w=256',
      // v03 has no `en`: it is dimmed, and drawn from the edition it leads with.
      '/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
    ])
  })

  it('dims a volume the chosen edition does not cover, rather than hiding it', async () => {
    const host = await settleWith({ editionSelector: true })
    const select = host.querySelector('select') as HTMLSelectElement
    act(() => {
      select.value = 'en'
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })
    const items = [...host.querySelectorAll('.volumes li')]
    expect(items).toHaveLength(2)
    expect(items[0]?.classList.contains('without')).toBe(false)
    expect(items[1]?.classList.contains('without')).toBe(true)
  })

  it('goes back to every edition when All is chosen again', async () => {
    const host = await settleWith({ editionSelector: true })
    const select = host.querySelector('select') as HTMLSelectElement
    act(() => {
      select.value = 'en'
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })
    act(() => {
      select.value = 'all'
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(host.querySelector('.volumes img')?.getAttribute('src')).toBe(
      '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
    )
    expect(
      [...host.querySelectorAll('.volumes li')].some((li) =>
        li.classList.contains('without'),
      ),
    ).toBe(false)
  })

  /**
   * `Cover.tsx` remembers a failed cover *by `src`* rather than as a
   * boolean, so a series whose cover URL changes is retried rather than left
   * broken for the life of the page. `Series.tsx` hands `VolumeTile.tsx` the
   * shown edition, whose `cover` feeds a `Cover` kept mounted across an
   * edition change by the `<VolumeTile key={w.slug}>` around it, so here
   * the URL changes under a live `Cover` instance, and the discriminating
   * mutation (`if (failed === src)` → `if (failed !== undefined)`) leaves
   * the placeholder up forever once any cover has ever failed, regardless of
   * a later `src` change — so this test must check both directions: the
   * placeholder appears on failure, and a *different* URL clears it again.
   */
  it('retries a volume cover under a new edition’s URL rather than leaving it broken forever', async () => {
    const host = await settleWith({ editionSelector: true })
    // The first volume, `gotoubun-v01` — the one with both a `raw` and an
    // `en` edition, so switching the selector actually changes its cover
    // URL. Scoped to this one `<li>` rather than `.volumes` as a whole:
    // `gotoubun-v03` only carries `raw`, so its `<img>` never fails and
    // would otherwise satisfy a bare `.volumes img` query regardless of
    // what happened to the first volume's cover.
    const firstLi = host.querySelectorAll('.volumes li')[0] as HTMLElement
    const imgBefore = firstLi.querySelector('img')
    expect(imgBefore?.getAttribute('src')).toBe(
      '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
    )

    // jsdom loads no images at all, so the failure has to be delivered the
    // way the browser would deliver it.
    act(() => {
      imgBefore?.dispatchEvent(new Event('error'))
    })
    expect(firstLi.querySelector('img')).toBeNull()
    expect(firstLi.querySelector('.cover-missing')).not.toBeNull()

    const select = host.querySelector('select') as HTMLSelectElement
    act(() => {
      select.value = 'en'
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })

    // A different edition is a different cover URL — the failure that was
    // remembered for the old `src` must not apply to this one.
    expect(firstLi.querySelector('.cover-missing')).toBeNull()
    expect(firstLi.querySelector('img')?.getAttribute('src')).toBe(
      '/api/works/gotoubun-v01/en/pages/0/thumb?v=c0ffee-0-1&w=256',
    )
  })

  /**
   * A link from one series to another reuses this `Series` instance, as
   * `Routes.test.tsx`'s "navigating from one work to another" test reuses
   * `Reader` when nothing keys it, so this drives a real `useNavigate()`
   * rather than a second `mount()`, which would hand back a fresh instance
   * whatever the page carried over. The chosen edition is `?edition=`, which
   * the link to the next series does not carry.
   */
  it('forgets the chosen edition when the reader navigates to a different series', async () => {
    vi.mocked(library.oneSeries).mockImplementation((id) =>
      Promise.resolve(
        id === 7
          ? {
              series: card(),
              works: [
                work({
                  editions: [
                    edition({ key: 'raw', label: 'Manga (RAW)', pages: 180 }),
                    edition({ key: 'en', label: 'Manga', pages: 178 }),
                  ],
                }),
              ],
            }
          : {
              series: card({ id: 9, title: 'A Different Series' }),
              works: [
                work({
                  id: 4,
                  slug: 'different-v01',
                  title: 'A Different Series v01',
                  editions: [edition({ key: 'raw', label: 'Manga (RAW)' })],
                }),
              ],
            },
      ),
    )

    let navigate: ReturnType<typeof useNavigate> | undefined
    function Nav() {
      navigate = useNavigate()
      return (
        <Routes>
          <Route path="/series/:id" element={<Series />} />
        </Routes>
      )
    }
    let host!: HTMLElement
    await act(async () => {
      host = mount(
        // `editionSelector` is on in `browseModule.defaults` already, so this
        // needs no override — the provider is what makes `Series` see it.
        <BrowsePrefsContext.Provider value={browseModule.defaults}>
          <MemoryRouter initialEntries={['/series/7']}>
            <Nav />
          </MemoryRouter>
        </BrowsePrefsContext.Provider>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })

    const select = host.querySelector('select') as HTMLSelectElement
    act(() => {
      select.value = 'en'
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(select.value).toBe('en')

    await act(async () => {
      navigate?.('/series/9')
      await Promise.resolve()
      await Promise.resolve()
    })

    const selectAfter = host.querySelector('select') as HTMLSelectElement
    expect(selectAfter.value).toBe('all')
    expect(
      [...host.querySelectorAll('.volumes li')].some((li) =>
        li.classList.contains('without'),
      ),
    ).toBe(false)
  })

  /**
   * Under a chosen edition each tile draws that edition's `cover`, which is
   * `null` for an edition with no page, and a volume without the chosen
   * edition draws the cover of the edition it leads with, `editions[0]`.
   */
  it('draws the missing-cover box for a chosen edition with no page, and a volume without it from the edition it leads with', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({
          editions: [
            edition({ key: 'raw', label: 'Manga (RAW)', pages: 180 }),
            edition({ key: 'en', label: 'Manga', pages: 0, cover: null }),
          ],
        }),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          title: 'Go-Toubun no Hanayome v03',
          volume: 3,
          editions: [
            edition({ key: 'raw', cover: coverOf('gotoubun-v03', 'raw') }),
            edition({
              key: 'fan',
              label: 'Fan',
              cover: coverOf('gotoubun-v03', 'fan'),
            }),
          ],
        }),
      ],
    })
    const host = await settleWith({ editionSelector: true })
    const select = host.querySelector('select') as HTMLSelectElement
    act(() => {
      select.value = 'en'
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(
      [...host.querySelectorAll('.volumes li')].map((li) => [
        li.querySelector('.title')?.textContent,
        li.querySelector('img')?.getAttribute('src') ?? null,
        li.querySelector('.cover-missing')?.textContent ?? null,
        li.classList.contains('without'),
      ]),
    ).toEqual([
      ['Go-Toubun no Hanayome v01', null, 'Go-Toubun no Hanayome v01', false],
      [
        'Go-Toubun no Hanayome v03',
        '/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
        null,
        true,
      ],
    ])
  })

  /**
   * **The chosen edition is in the address** (spec
   * `2026-10-28-loading-library-design.md` §5.1): `?edition=<key>`, "all" left
   * out, each change written with `replace`.
   */
  describe('in the address', () => {
    /** The address and how it was arrived at. */
    function Where() {
      const location = useLocation()
      const type = useNavigationType()
      const navigate = useNavigate()
      return (
        <>
          <output data-testid="where">
            {JSON.stringify({
              at: location.pathname + location.search,
              type,
            })}
          </output>
          <button
            type="button"
            data-testid="back"
            onClick={() => {
              void navigate(-1)
            }}
          >
            back
          </button>
        </>
      )
    }

    const where = (host: HTMLElement) =>
      JSON.parse(
        host.querySelector('[data-testid="where"]')?.textContent ?? 'null',
      ) as { at: string; type: string }

    /**
     * The page at the second of `entries`, the first standing before it, for
     * an account that may download. Drawn again with another `editionSelector`
     * through `rerender`, the router keeps its place in the history.
     *
     * With the panel off, so each tile's download is on its cover's corner,
     * where `downloads` reads it: in `button` mode a tile draws none outside
     * its panel.
     */
    const page = (
      entries: MemoryRouterProps['initialEntries'],
      editionSelector: boolean,
    ) => (
      <BrowsePrefsContext.Provider
        value={{ ...browseModule.defaults, editionSelector, panel: 'off' }}
      >
        <GateContext.Provider value={{ who: who(), signOut: () => {} }}>
          <MemoryRouter initialEntries={entries} initialIndex={1}>
            <Routes>
              <Route path="/series/:id" element={<Series />} />
              <Route path="*" element={null} />
            </Routes>
            <Where />
          </MemoryRouter>
        </GateContext.Provider>
      </BrowsePrefsContext.Provider>
    )

    const mountAt = async (
      entries: MemoryRouterProps['initialEntries'],
      editionSelector = true,
    ) => {
      let host!: HTMLElement
      await act(async () => {
        host = mount(page(entries, editionSelector))
      })
      await flush()
      await flush()
      return host
    }

    /** Each tile by its cover's `src` and whether it is dimmed. */
    const tiles = (host: HTMLElement) =>
      [...host.querySelectorAll('.volumes li')].map((li) => [
        li.querySelector('img')?.getAttribute('src'),
        li.classList.contains('without'),
      ])

    /**
     * Each tile's download on its cover's corner, by its address, `null`
     * where it offers none.
     */
    const downloads = (host: HTMLElement) =>
      [...host.querySelectorAll('.volumes > li')].map(
        (li) =>
          li
            .querySelector(':scope > .tile-body > a.get')
            ?.getAttribute('href') ?? null,
      )

    const choose = (host: HTMLElement, key: string) =>
      act(async () => {
        const select = host.querySelector('select') as HTMLSelectElement
        select.value = key
        select.dispatchEvent(new Event('change', { bubbles: true }))
      })

    /** Every tile drawn from the edition it leads with, none dimmed. */
    const leading = [
      ['/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256', false],
      ['/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256', false],
    ]
    const leadingDownloads = [
      '/api/works/gotoubun-v01/raw/download',
      '/api/works/gotoubun-v03/raw/download',
    ]

    it('draws every tile as with no ?edition= while the selector is off, and leaves the address as it is', async () => {
      const host = await mountAt(['/before', '/series/7?edition=en'], false)
      expect(host.querySelector('.edition-selector')).toBeNull()
      expect(tiles(host)).toEqual(leading)
      expect(downloads(host)).toEqual(leadingDownloads)
      expect(where(host)).toEqual({ at: '/series/7?edition=en', type: 'POP' })
    })

    it('keeps an edition chosen on the page in the address while the selector is switched off, and applies it again once it is back on', async () => {
      const entries = ['/before', '/series/7']
      const host = await mountAt(entries, true)
      await choose(host, 'en')
      const chosen = [
        ['/api/works/gotoubun-v01/en/pages/0/thumb?v=c0ffee-0-1&w=256', false],
        ['/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256', true],
      ]
      expect(where(host)).toEqual({
        at: '/series/7?edition=en',
        type: 'REPLACE',
      })
      expect(tiles(host)).toEqual(chosen)

      rerender(page(entries, false))
      await flush()
      expect(host.querySelector('.edition-selector')).toBeNull()
      expect(tiles(host)).toEqual(leading)
      expect(downloads(host)).toEqual(leadingDownloads)
      expect(where(host)).toEqual({
        at: '/series/7?edition=en',
        type: 'REPLACE',
      })

      rerender(page(entries, true))
      await flush()
      expect((host.querySelector('select') as HTMLSelectElement).value).toBe(
        'en',
      )
      expect(tiles(host)).toEqual(chosen)
      expect(where(host)).toEqual({
        at: '/series/7?edition=en',
        type: 'REPLACE',
      })
      await act(async () => {
        host.querySelector<HTMLButtonElement>('[data-testid="back"]')?.click()
      })
      expect(where(host).at).toBe('/before')
    })

    it('applies ?edition= again once the selector is switched back on', async () => {
      const entries = ['/before', '/series/7?edition=en']
      const host = await mountAt(entries, false)
      expect(tiles(host)).toEqual(leading)
      rerender(page(entries, true))
      expect((host.querySelector('select') as HTMLSelectElement).value).toBe(
        'en',
      )
      expect(tiles(host)).toEqual([
        ['/api/works/gotoubun-v01/en/pages/0/thumb?v=c0ffee-0-1&w=256', false],
        ['/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256', true],
      ])
      expect(downloads(host)).toEqual([
        '/api/works/gotoubun-v01/en/download',
        null,
      ])
      expect(where(host)).toEqual({ at: '/series/7?edition=en', type: 'POP' })
    })

    it('selects the edition ?edition= names on arrival', async () => {
      const host = await mountAt(['/before', '/series/7?edition=en'])
      expect((host.querySelector('select') as HTMLSelectElement).value).toBe(
        'en',
      )
      expect(tiles(host)).toEqual([
        ['/api/works/gotoubun-v01/en/pages/0/thumb?v=c0ffee-0-1&w=256', false],
        ['/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256', true],
      ])
    })

    it('reads an ?edition= this series does not have as All', async () => {
      const host = await mountAt(['/before', '/series/7?edition=fan'])
      expect((host.querySelector('select') as HTMLSelectElement).value).toBe(
        'all',
      )
      expect(tiles(host)).toEqual([
        ['/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256', false],
        ['/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256', false],
      ])
    })

    it('writes each choice with replace, keeping every other parameter, and leaves All out', async () => {
      const host = await mountAt(['/before', '/series/7?other=1'])
      await choose(host, 'en')
      expect(where(host)).toEqual({
        at: '/series/7?other=1&edition=en',
        type: 'REPLACE',
      })
      expect(tiles(host)).toEqual([
        ['/api/works/gotoubun-v01/en/pages/0/thumb?v=c0ffee-0-1&w=256', false],
        ['/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256', true],
      ])
      await choose(host, 'all')
      expect(where(host)).toEqual({ at: '/series/7?other=1', type: 'REPLACE' })
      expect(tiles(host)).toEqual([
        ['/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256', false],
        ['/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256', false],
      ])

      await act(async () => {
        host.querySelector<HTMLButtonElement>('[data-testid="back"]')?.click()
      })
      expect(where(host).at).toBe('/before')
    })
  })
})

describe('Series, the alignment panel', () => {
  beforeEach(() => {
    // Unlike the `describe`s above, these tests assert on
    // `library.work`'s call count and arguments — assertions that leak
    // across `it` blocks sharing one `vi.fn()` unless each test starts
    // clean, the same reason the grid-layout `describe` clears here.
    vi.clearAllMocks()
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({ aligned: true }),
        work({ id: 2, slug: 'gotoubun-v03', volume: 3 }),
      ],
    })
    vi.mocked(library.work).mockResolvedValue({
      ...work({ aligned: true }),
      series: null,
      alignments: [
        {
          from: 'raw',
          to: 'en',
          verdict: 'confident',
          slots: 180,
          paired: 178,
        },
        { from: 'raw', to: 'en-fan', verdict: null, slots: null, paired: null },
      ],
    })
  })

  const open = async (host: HTMLElement, index = 0) => {
    const buttons = host.querySelectorAll('.volumes .panel-open')
    await act(async () => {
      ;(buttons[index] as HTMLButtonElement).click()
      await Promise.resolve()
      await Promise.resolve()
    })
  }

  it('offers a button per volume and fetches nothing until one is pressed', async () => {
    const host = await settleWith({ panel: 'button' })
    expect(host.querySelectorAll('.volumes .panel-open')).toHaveLength(2)
    expect(vi.mocked(library.work)).not.toHaveBeenCalled()
  })

  it('shows the verdict and the paired count, which no list route carries', async () => {
    const host = await settleWith({ panel: 'button' })
    await open(host)
    const rows = [...host.querySelectorAll('.alignment-panel li')].map(
      (li) => li.textContent,
    )
    expect(rows[0]).toContain('raw → en')
    expect(rows[0]).toContain('confident')
    expect(rows[0]).toContain('178 of 180')
  })

  it('says an unaligned pair is unaligned rather than printing null', async () => {
    const host = await settleWith({ panel: 'button' })
    await open(host)
    const rows = [...host.querySelectorAll('.alignment-panel li')].map(
      (li) => li.textContent,
    )
    expect(rows[1]).toContain('raw → en-fan')
    expect(rows[1]).toContain('not aligned')
    expect(rows[1]).not.toContain('null')
  })

  it('fetches one volume once, however many times it is opened', async () => {
    const host = await settleWith({ panel: 'button' })
    await open(host)
    await open(host)
    expect(vi.mocked(library.work)).toHaveBeenCalledTimes(1)
    expect(vi.mocked(library.work)).toHaveBeenCalledWith('gotoubun-v01')

    // The two opens above are the same volume, so a cache keyed wrong —
    // by index, or by a single "have I fetched anything yet" flag rather
    // than by slug — would still satisfy both assertions above. Only a
    // *different* volume tells a correct per-slug cache apart from one of
    // those: it must still fetch, and by its own slug.
    await open(host, 1)
    expect(vi.mocked(library.work)).toHaveBeenCalledTimes(2)
    expect(vi.mocked(library.work)).toHaveBeenCalledWith('gotoubun-v03')
  })

  it('offers no button at all when the panel is off', async () => {
    const host = await settleWith({ panel: 'off' })
    expect(host.querySelector('.panel-open')).toBeNull()
    expect(host.querySelector('.alignment-panel')).toBeNull()
  })

  it('opens on focus when it is set to follow the selection', async () => {
    const host = await settleWith({ panel: 'on-select' })
    expect(host.querySelector('.panel-open')).toBeNull()
    // The *second* link, not the first — so "a panel opened somewhere"
    // cannot pass for "the panel opened for the volume that was actually
    // focused". An implementation that always reveals the first volume
    // regardless of focus target would still satisfy a weaker assertion
    // that only checks `.alignment-panel` exists.
    const links = host.querySelectorAll('.volumes a')
    const link = links[1] as HTMLAnchorElement
    await act(async () => {
      link.dispatchEvent(new FocusEvent('focusin', { bubbles: true }))
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(host.querySelector('.alignment-panel')).not.toBeNull()
    expect(vi.mocked(library.work)).toHaveBeenCalledWith('gotoubun-v03')
    expect(vi.mocked(library.work)).not.toHaveBeenCalledWith('gotoubun-v01')
  })

  it('still navigates on click even though on-select also listens for hover and focus', async () => {
    const host = await settleWith({ panel: 'on-select' })
    const link = host.querySelector('.volumes a') as HTMLAnchorElement
    await act(async () => {
      link.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    // If a hover or focus handler had swallowed the click —
    // `stopPropagation` ahead of react-router's own listener, or a
    // `preventDefault` added here — the series page would still be showing.
    expect(host.querySelector('h1')).toBeNull()
    expect(host.querySelector('[data-testid="reader"]')).not.toBeNull()
  })

  it('says so when the detail cannot be read', async () => {
    vi.mocked(library.work).mockRejectedValue(
      new Error('/api/library/works/gotoubun-v01: 500'),
    )
    const host = await settleWith({ panel: 'button' })
    await open(host)
    expect(host.querySelector('.alignment-panel')?.textContent).toContain('500')
  })

  it('asks once for a volume whose detail cannot be read, and says why at each open', async () => {
    vi.mocked(library.work).mockRejectedValue(
      new Error('/api/library/works/gotoubun-v01: 500'),
    )
    const host = await settleWith({ panel: 'button' })
    await open(host)
    await open(host)
    expect(host.querySelector('.alignment-panel'), 'closed').toBeNull()
    // A failure is the volume's detail for the page's life, as an answer
    // is, so reopening its panel says why without asking again.
    await open(host)
    expect(host.querySelector('.alignment-panel')?.textContent).toContain('500')
    expect(vi.mocked(library.work)).toHaveBeenCalledTimes(1)
  })

  it('fetches once, not twice, when hover and focus both land on the same tile before the request settles', async () => {
    // A real mouse click first moves focus to the link, then fires the
    // click — so "hover onto a tile, then click it" routes through both
    // `onMouseEnter` and `onFocusCapture` before the first request can
    // possibly have returned. React's `onMouseEnter` listens for the
    // native `mouseover` event, not `mouseenter` — jsdom does not dispatch
    // `mouseenter` in a way React's delegated listener observes, so this
    // must dispatch `mouseover`.
    const host = await settleWith({ panel: 'on-select' })
    const link = host.querySelectorAll('.volumes a')[0] as HTMLAnchorElement
    act(() => {
      link.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }))
    })
    act(() => {
      link.dispatchEvent(new FocusEvent('focusin', { bubbles: true }))
    })
    // Both handlers have already run synchronously, and the mocked
    // `work()` promise has not had a microtask tick to resolve yet — so
    // the panel must still read as loading, not as some sentinel a
    // same-slug in-flight guard might have written in its place.
    expect(host.querySelector('.alignment-panel')?.textContent).toContain(
      'Reading',
    )
    await act(async () => {
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(vi.mocked(library.work)).toHaveBeenCalledTimes(1)
  })

  it('opens on hover when it is set to follow the selection', async () => {
    const host = await settleWith({ panel: 'on-select' })
    expect(host.querySelector('.panel-open')).toBeNull()
    // The *second* link, not the first — same reasoning as the focus test
    // above: "a panel opened somewhere" must not pass for "the panel
    // opened for the volume actually hovered".
    const links = host.querySelectorAll('.volumes a')
    const link = links[1] as HTMLAnchorElement
    await act(async () => {
      link.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }))
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(host.querySelector('.alignment-panel')).not.toBeNull()
    expect(vi.mocked(library.work)).toHaveBeenCalledWith('gotoubun-v03')
    expect(vi.mocked(library.work)).not.toHaveBeenCalledWith('gotoubun-v01')
  })

  /**
   * The toggle belongs at the button's own `onClick`, not inside `reveal`:
   * `reveal(slug)` always asks for `slug`'s panel, and `on-select`'s hover and
   * focus paths call `reveal` too, so a toggle there would close the panel the
   * second time a pointer merely passed back over the same tile. The button's
   * toggle is what lets the panel close once any button has opened it.
   */
  it('closes on a second press, and reopening costs no second request', async () => {
    const host = await settleWith({ panel: 'button' })
    const button = host.querySelectorAll(
      '.volumes .panel-open',
    )[0] as HTMLButtonElement

    await open(host)
    expect(button.getAttribute('aria-expanded')).toBe('true')
    expect(host.querySelector('.alignment-panel')).not.toBeNull()

    await act(async () => {
      button.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(host.querySelector('.alignment-panel')).toBeNull()

    // Reopening must not refetch — the cache from the first open still holds.
    await open(host)
    expect(button.getAttribute('aria-expanded')).toBe('true')
    expect(host.querySelector('.alignment-panel')).not.toBeNull()
    expect(vi.mocked(library.work)).toHaveBeenCalledTimes(1)
  })

  it('renders a verdict with no count when the pair has a verdict but no slot data', async () => {
    // `AlignmentPanel` guards the count span with
    // `a.paired !== null && a.slots !== null`; the shared fixture above
    // only ever pairs a non-null verdict with non-null counts, or a null
    // verdict with null everything, so that guard is never exercised.
    // This fixture is the missing combination: a real verdict whose pair
    // still has no slot data.
    vi.mocked(library.work).mockResolvedValue({
      ...work({ aligned: true }),
      series: null,
      alignments: [
        { from: 'raw', to: 'en', verdict: 'weak', slots: null, paired: null },
      ],
    })
    const host = await settleWith({ panel: 'button' })
    await open(host)
    const row = host.querySelector('.alignment-panel li')
    expect(row?.textContent).toContain('weak')
    expect(row?.querySelector('.paired')).toBeNull()
  })

  /**
   * `derive` aligns only editions whose files the match pass scored at or
   * above its bar, so `alignments.length === 0` is the state of many volumes
   * however many editions they hold. The panel must tell "truly nothing to
   * pair" (fewer than two editions) apart from "has something to pair and
   * simply has not been aligned yet" (two or more). This test is the first
   * case, where the existing sentence is correct.
   */
  it('says a single-edition volume has nothing to pair, when that is true', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [work({ editions: [edition()] })],
    })
    vi.mocked(library.work).mockResolvedValue({
      ...work({ editions: [edition()] }),
      series: { id: 7, title: 'Go-Toubun no Hanayome' },
      alignments: [],
    })
    const host = await settleWith({ panel: 'button' })
    await open(host)
    // A work in a series is a volume; `SeriesGrid.test.tsx` holds a book's.
    expect(host.querySelector('.alignment-panel')?.textContent).toBe(
      'This volume has one edition, so there is nothing to pair it with.',
    )
  })

  /**
   * A series' work with no volume number, an extra or an art book, is still
   * one of its volumes: the noun follows the series, never the number.
   */
  it('calls a work in a series a volume though it has no volume number', async () => {
    const extra = work({ volume: null, editions: [edition()] })
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [extra],
    })
    vi.mocked(library.work).mockResolvedValue({
      ...extra,
      series: { id: 7, title: 'Go-Toubun no Hanayome' },
      alignments: [],
    })
    const host = await settleWith({ panel: 'button' })
    await open(host)
    expect(host.querySelector('.alignment-panel')?.textContent).toBe(
      'This volume has one edition, so there is nothing to pair it with.',
    )
  })

  /**
   * The second case: a volume with two editions and no alignments is not
   * "one edition, nothing to pair with" — that sentence is false on this
   * fixture. The table layout renders the same two editions as two columns
   * on one screen, so the wrong sentence and the correct data would have
   * appeared together.
   */
  it('does not claim a single edition when the volume has two and simply has not been aligned', async () => {
    const editions = [edition(), edition({ key: 'en', label: 'English' })]
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [work({ editions })],
    })
    vi.mocked(library.work).mockResolvedValue({
      ...work({ editions }),
      series: null,
      alignments: [],
    })
    const host = await settleWith({ panel: 'button' })
    await open(host)
    const text = host.querySelector('.alignment-panel')?.textContent
    expect(text).not.toContain('one edition')
    expect(text).toContain('No alignment recorded.')
  })
})

/**
 * **A volume's content matches, an administrator's (spec §6).** The marks
 * come from the volume's own read, which carries them; the series' cards
 * carry none, so these fixtures give the card editions no mark.
 */
describe('Series, a volume’s content matches', () => {
  /** Go-Toubun v01's editions as its series card has them. */
  const cardEditions = () => [
    edition(),
    edition({ key: 'en', label: 'English' }),
    edition({ key: 'en-fan', label: 'English (fan)' }),
  ]
  /** The same as the volume's own read has them: two joined by content. */
  const markedEditions = () => [
    edition({ matched: null }),
    edition({ key: 'en', label: 'English', matched: { id: 5, score: 0.93 } }),
    edition({
      key: 'en-fan',
      label: 'English (fan)',
      matched: { id: 7, score: 0.88 },
    }),
  ]
  const third = work({
    id: 2,
    slug: 'gotoubun-v03',
    title: 'Go-Toubun no Hanayome v03',
    volume: 3,
  })
  /** Volume 1's own read, its editions marked unless `over` says otherwise. */
  const detail = (
    over: Partial<library.WorkDetail> = {},
  ): library.WorkDetail => ({
    ...work({ editions: markedEditions() }),
    series: { id: 7, title: 'Go-Toubun no Hanayome' },
    alignments: [],
    kept_apart: [],
    ...over,
  })
  /**
   * A pair a Split keeps apart, its other file in volume `volume`, set apart
   * by Split `split`, else by a Split of its own.
   */
  const keptFrom = (
    id: number,
    series: string,
    volume: number | null,
    split = id,
    slug = `other-${id}`,
  ): library.KeptApart => ({ id, split, series, volume, slug })
  const REFUSED =
    'a scan or another library job is running; split again once it has finished'

  /** Volume 1 answers `first` while `answer` is unset, volume 3 its own. */
  let answer: (() => Promise<library.WorkDetail>) | undefined
  const serveDetail = (first: library.WorkDetail) => {
    answer = undefined
    vi.mocked(library.work).mockImplementation((slug) =>
      slug === 'gotoubun-v01'
        ? (answer?.() ?? Promise.resolve(first))
        : Promise.resolve({ ...third, alignments: [], series: null }),
    )
  }

  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [work({ editions: cardEditions() }), third],
    })
    serveDetail(detail())
  })

  const admin = () => settleWith({ panel: 'button' }, who({ admin: true }))

  /** Each line of the marks, its words and its button's, in the order drawn. */
  const marksIn = (tile: Element) =>
    [...tile.querySelectorAll('.match-marks li > .mark')].map((mark) => [
      mark.querySelector(':scope > p')?.textContent,
      mark.querySelector(':scope > button')?.textContent,
    ])
  /** The `index`th button named `name` in the marks. */
  const buttonIn = (tile: Element, name: string, index = 0) => {
    const found = tile.querySelectorAll<HTMLButtonElement>(
      `.match-marks button[name="${name}"]`,
    )[index]
    if (found === undefined) throw new Error(`no ${name} button ${index}`)
    return found
  }
  const asking = (tile: Element) =>
    tile.querySelector('.match-marks [role="group"]')
  const splitHolds = (tile: Element) =>
    [...tile.querySelectorAll('.match-marks button[name="split"]')].map(holdOf)

  it('shows an administrator one mark per edition joined by content, each its own key beside its own score, under the alignment detail and over the pairs kept apart', async () => {
    serveDetail(
      detail({ kept_apart: [keptFrom(9, 'Go-Toubun no Hanayome', 5)] }),
    )
    const tile = await openTile(await admin())
    expect(marksIn(tile)).toEqual([
      ['en matched by content · 0.93', 'Split…'],
      ['en-fan matched by content · 0.88', 'Split…'],
      ['kept apart from Go-Toubun no Hanayome v05', 'Undo'],
    ])
    expect(
      [...tile.querySelectorAll('.match-marks .pair')].map(
        (k) => k.textContent,
      ),
    ).toEqual(['en', 'en-fan'])
    expect(
      [
        ...(tile.querySelector('.tile-panel > .edition-group')?.children ?? []),
      ].map((part) => part.className),
    ).toEqual(['alignment-panel', 'match-marks'])
  })

  it('shows a reader no mark, no Undo and no group, though the volume’s read carried them', async () => {
    serveDetail(
      detail({ kept_apart: [keptFrom(9, 'Go-Toubun no Hanayome', 5)] }),
    )
    const tile = await openTile(
      await settleWith({ panel: 'button' }, who({ admin: false })),
    )
    // Read and drawn, so nothing below is missing for want of a read.
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    expect(tile.querySelector('.alignment-panel')?.textContent).toBe(
      'No alignment recorded.',
    )
    expect(tile.querySelector('.match-marks')).toBeNull()
    expect(tile.querySelector('.edition-group')).toBeNull()
    expect(tile.querySelector('.tile-panel button[name="split"]')).toBeNull()
    expect(
      tile.querySelector('.tile-panel button[name="undo-split"]'),
    ).toBeNull()
  })

  it('names the volume on the other side of each pair a Split keeps apart, beside its Undo', async () => {
    serveDetail(
      detail({
        editions: [edition()],
        kept_apart: [
          keptFrom(9, 'Go-Toubun no Hanayome', 5),
          keptFrom(10, 'Go-Toubun no Hanayome', 5.5),
          keptFrom(11, 'The Quintessential Quintuplets', null),
        ],
      }),
    )
    const tile = await openTile(await admin())
    expect(marksIn(tile)).toEqual([
      ['kept apart from Go-Toubun no Hanayome v05', 'Undo'],
      ['kept apart from Go-Toubun no Hanayome v05.5', 'Undo'],
      ['kept apart from The Quintessential Quintuplets', 'Undo'],
    ])
  })

  it('names a range on the other side of a pair by both its ends', async () => {
    serveDetail(
      detail({
        editions: [edition()],
        kept_apart: [
          { ...keptFrom(9, 'Oshinoko', 1), volume_end: 3 },
          { ...keptFrom(10, 'Oshinoko', 1), volume_end: null },
          { ...keptFrom(11, 'Oshinoko', 10.5), volume_end: 12 },
        ],
      }),
    )
    const tile = await openTile(await admin())
    expect(marksIn(tile)).toEqual([
      ['kept apart from Oshinoko v01–03', 'Undo'],
      ['kept apart from Oshinoko v01', 'Undo'],
      ['kept apart from Oshinoko v10.5–12', 'Undo'],
    ])
  })

  it('draws one line per Split, naming each volume it keeps this one apart from once, each line with one Undo naming the Split’s first pair', async () => {
    serveDetail(
      detail({
        editions: [edition()],
        kept_apart: [
          keptFrom(9, 'Go-Toubun no Hanayome', 5, 9, 'gotoubun-v05'),
          keptFrom(10, 'Go-Toubun no Hanayome (fan)', 5, 9, 'fan-v05'),
          keptFrom(11, 'Go-Toubun no Hanayome', 5, 9, 'gotoubun-v05'),
          keptFrom(12, 'The Quintessential Quintuplets', null),
          keptFrom(13, 'Go-Toubun no Hanayome', 6, 15, 'gotoubun-v06'),
          keptFrom(14, 'Go-Toubun no Hanayome (fan)', 6, 15, 'fan-v06'),
          keptFrom(15, 'Go-Toubun no Hanayome (raw)', 6, 15, 'raw-v06'),
        ],
      }),
    )
    const tile = await openTile(await admin())
    expect(marksIn(tile)).toEqual([
      [
        'kept apart from Go-Toubun no Hanayome v05 and Go-Toubun no Hanayome (fan) v05',
        'Undo',
      ],
      ['kept apart from The Quintessential Quintuplets', 'Undo'],
      [
        'kept apart from Go-Toubun no Hanayome v06, Go-Toubun no Hanayome (fan) v06 and Go-Toubun no Hanayome (raw) v06',
        'Undo',
      ],
    ])
    expect(
      [
        ...tile.querySelectorAll<HTMLButtonElement>(
          '.match-marks button[name="undo-split"]',
        ),
      ].map((b) => b.dataset.pair),
    ).toEqual(['9', '12', '13'])
  })

  it('undoes a whole Split with one press of its one Undo, then gives focus to the Split… of an edition rejoined by any of its pairs', async () => {
    serveDetail(
      detail({
        editions: [edition()],
        kept_apart: [
          keptFrom(9, 'Go-Toubun no Hanayome', 5, 10, 'gotoubun-v05'),
          keptFrom(10, 'Go-Toubun no Hanayome (fan)', 5, 10, 'fan-v05'),
        ],
      }),
    )
    vi.mocked(matches.undoSplit).mockResolvedValue({ derive: emptyDerive })
    const tile = await openTile(await admin())
    expect(marksIn(tile)).toHaveLength(1)
    // The Split's other pair, not the one Undo names, rejoined en.
    serveDetail(
      detail({
        editions: [
          edition(),
          edition({
            key: 'en',
            label: 'English',
            matched: { id: 10, score: 0.9 },
          }),
        ],
      }),
    )
    await press(buttonIn(tile, 'undo-split'))
    await land()
    expect(vi.mocked(matches.undoSplit).mock.calls).toEqual([[9]])
    expect(marksIn(tile)).toEqual([['en matched by content · 0.90', 'Split…']])
    expect(document.activeElement).toBe(buttonIn(tile, 'split'))
  })

  it('asks before a Split, under the mark pressed, holding that Split… meanwhile, and its Cancel sends nothing and gives focus back to that Split…', async () => {
    const tile = await openTile(await admin())
    await press(buttonIn(tile, 'split', 1))
    const question = asking(tile)
    expect(question?.getAttribute('aria-label')).toBe(
      'Split en-fan off this volume',
    )
    expect(question?.closest('li')?.querySelector('.pair')?.textContent).toBe(
      'en-fan',
    )
    expect(question?.querySelector('p')?.textContent).toBe(
      'Split en-fan off this volume? Its file goes back to where its own name puts it, unless it matches another book or volume.',
    )
    expect(
      [...(question?.querySelectorAll('button') ?? [])].map((b) => [
        b.textContent,
        holdOf(b),
      ]),
    ).toEqual([
      ['Split en-fan', 'free'],
      ['Cancel', 'free'],
    ])
    expect(splitHolds(tile)).toEqual(['free', 'held'])

    await press(buttonIn(tile, 'cancel-split'))
    expect(asking(tile)).toBeNull()
    expect(splitHolds(tile)).toEqual(['free', 'free'])
    expect(vi.mocked(matches.splitMatch)).not.toHaveBeenCalled()
    expect(document.activeElement).toBe(buttonIn(tile, 'split', 1))
  })

  it('splits the edition pressed, saying Splitting… and holding every button while it is out, then reads the series and the volume again and gives focus to the Undo of the pair split', async () => {
    const split = deferred<matches.SplitAnswer>()
    vi.mocked(matches.splitMatch).mockReturnValue(split.promise)
    const tile = await openTile(await admin())
    await press(buttonIn(tile, 'split', 1))
    await press(buttonIn(tile, 'confirm-split'))
    expect(vi.mocked(matches.splitMatch).mock.calls).toEqual([
      [7, 'gotoubun-v01', 'en-fan'],
    ])
    expect(buttonIn(tile, 'confirm-split').textContent).toBe('Splitting…')
    expect(
      [...tile.querySelectorAll('.match-marks button')].map((b) => [
        b.getAttribute('name'),
        holdOf(b),
      ]),
    ).toEqual([
      ['split', 'held'],
      ['split', 'held'],
      ['confirm-split', 'held'],
      ['cancel-split', 'held'],
    ])

    // The derive took en-fan off the volume, and keeps the two apart.
    vi.mocked(library.oneSeries).mockClear()
    vi.mocked(library.work).mockClear()
    serveDetail(
      detail({
        editions: markedEditions().slice(0, 2),
        kept_apart: [keptFrom(7, 'Go-Toubun no Hanayome (fan)', 1)],
      }),
    )
    split.resolve({ split: [7], derive: emptyDerive })
    await land()
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    expect(marksIn(tile)).toEqual([
      ['en matched by content · 0.93', 'Split…'],
      ['kept apart from Go-Toubun no Hanayome (fan) v01', 'Undo'],
    ])
    expect(asking(tile)).toBeNull()
    expect(splitHolds(tile)).toEqual(['free'])
    expect(document.activeElement).toBe(buttonIn(tile, 'undo-split'))
  })

  it('takes the question away once the Split answers, focus to the panel, and holds the marks until the volume’s read after it lands', async () => {
    vi.mocked(matches.splitMatch).mockResolvedValue({
      split: [7],
      derive: emptyDerive,
    })
    const tile = await openTile(await admin())
    const again = deferred<library.WorkDetail>()
    await press(buttonIn(tile, 'split', 1))
    answer = () => again.promise
    const confirm = buttonIn(tile, 'confirm-split')
    act(() => confirm.focus())
    await press(confirm)
    await land()
    // The Split has answered, so its question has gone, and the button that
    // had focus with it; the read is out, and the panel holds focus.
    expect(asking(tile)).toBeNull()
    expect(document.activeElement).toBe(tile.querySelector('.tile-panel'))
    expect(marksIn(tile)).toEqual([
      ['en matched by content · 0.93', 'Split…'],
      ['en-fan matched by content · 0.88', 'Split…'],
    ])
    expect(splitHolds(tile)).toEqual(['held', 'held'])

    // No Undo of the pair is drawn, so the panel keeps focus.
    again.resolve(detail({ editions: markedEditions().slice(0, 2) }))
    await land()
    expect(marksIn(tile)).toEqual([['en matched by content · 0.93', 'Split…']])
    expect(splitHolds(tile)).toEqual(['free'])
    expect(document.activeElement).toBe(tile.querySelector('.tile-panel'))
  })

  it('leaves focus where the person moved it while the read after a Split was out', async () => {
    vi.mocked(matches.splitMatch).mockResolvedValue({
      split: [7],
      derive: emptyDerive,
    })
    const tile = await openTile(await admin())
    const again = deferred<library.WorkDetail>()
    await press(buttonIn(tile, 'split', 1))
    answer = () => again.promise
    await press(buttonIn(tile, 'confirm-split'))
    await land()
    // Back to the volume's i, in its tile and out of its panel.
    const i = tile.querySelector('.panel-open') as HTMLButtonElement
    act(() => i.focus())
    again.resolve(
      detail({
        editions: markedEditions().slice(0, 2),
        kept_apart: [keptFrom(7, 'Go-Toubun no Hanayome (fan)', 1)],
      }),
    )
    await land()
    expect(marksIn(tile)).toHaveLength(2)
    expect(document.activeElement).toBe(i)
  })

  it('reads another volume’s detail again as its panel next opens, after a Split in this one', async () => {
    vi.mocked(matches.splitMatch).mockResolvedValue({
      split: [7],
      derive: emptyDerive,
    })
    const host = await admin()
    await openTile(host, 1)
    const tile = await openTile(host, 0)
    expect(vi.mocked(library.work).mock.calls).toEqual([
      ['gotoubun-v03'],
      ['gotoubun-v01'],
    ])
    await press(buttonIn(tile, 'split', 1))
    await press(buttonIn(tile, 'confirm-split'))
    await land()
    await openTile(host, 1)
    expect(vi.mocked(library.work).mock.calls).toEqual([
      ['gotoubun-v03'],
      ['gotoubun-v01'],
      ['gotoubun-v01'],
      ['gotoubun-v03'],
    ])
  })

  it('undoes a pair kept apart by its own id, saying Undoing… while it is out, then reads the volume again and gives focus to the Split… of the edition that rejoined', async () => {
    const undo = deferred<matches.UndoAnswer>()
    vi.mocked(matches.undoSplit).mockReturnValue(undo.promise)
    serveDetail(
      detail({
        editions: [edition()],
        kept_apart: [
          keptFrom(9, 'Go-Toubun no Hanayome', 5),
          keptFrom(10, 'Go-Toubun no Hanayome', 6),
        ],
      }),
    )
    const tile = await openTile(await admin())
    await press(buttonIn(tile, 'undo-split', 1))
    expect(vi.mocked(matches.undoSplit).mock.calls).toEqual([[10]])
    expect(
      [...tile.querySelectorAll('.match-marks button')].map((b) => [
        b.textContent,
        holdOf(b),
      ]),
    ).toEqual([
      ['Undo', 'held'],
      ['Undoing…', 'held'],
    ])

    // The pair joined en to the volume again.
    vi.mocked(library.work).mockClear()
    serveDetail(
      detail({
        editions: [
          edition(),
          edition({
            key: 'en',
            label: 'English',
            matched: { id: 10, score: 0.9 },
          }),
        ],
        kept_apart: [keptFrom(9, 'Go-Toubun no Hanayome', 5)],
      }),
    )
    undo.resolve({ derive: emptyDerive })
    await land()
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    expect(marksIn(tile)).toEqual([
      ['en matched by content · 0.90', 'Split…'],
      ['kept apart from Go-Toubun no Hanayome v05', 'Undo'],
    ])
    expect(holdOf(buttonIn(tile, 'undo-split'))).toBe('free')
    expect(document.activeElement).toBe(buttonIn(tile, 'split'))
  })

  it('draws a refused Split as the server’s sentence, keeps the question open with its buttons free and sending again, and reads nothing again', async () => {
    vi.mocked(matches.splitMatch).mockRejectedValue(
      new Error(
        `/api/library/matches/7/split: 409 ${JSON.stringify({ error: REFUSED })}`,
      ),
    )
    const tile = await openTile(await admin())
    await press(buttonIn(tile, 'split', 1))
    await press(buttonIn(tile, 'confirm-split'))
    await land()
    expect(
      tile.querySelector('.match-marks > [role="alert"]')?.textContent,
    ).toBe(REFUSED)
    expect(
      [...(asking(tile)?.querySelectorAll('button') ?? [])].map((b) => [
        b.textContent,
        holdOf(b),
      ]),
    ).toEqual([
      ['Split en-fan', 'free'],
      ['Cancel', 'free'],
    ])
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])

    // Pressed again, it sends again, and is refused again.
    await press(buttonIn(tile, 'confirm-split'))
    await land()
    expect(vi.mocked(matches.splitMatch).mock.calls).toEqual([
      [7, 'gotoubun-v01', 'en-fan'],
      [7, 'gotoubun-v01', 'en-fan'],
    ])
    expect(
      tile.querySelector('.match-marks > [role="alert"]')?.textContent,
    ).toBe(REFUSED)

    // Another Split… asked for takes the refusal away.
    await press(buttonIn(tile, 'split', 0))
    expect(tile.querySelector('.match-marks [role="alert"]')).toBeNull()
    expect(asking(tile)?.getAttribute('aria-label')).toBe(
      'Split en off this volume',
    )
  })

  it('draws a refused Split no more once its panel closes, and says it nowhere else: opened again, the panel shows none', async () => {
    vi.mocked(matches.splitMatch).mockRejectedValue(
      new Error(
        `/api/library/matches/7/split: 409 ${JSON.stringify({ error: REFUSED })}`,
      ),
    )
    const host = await admin()
    const tile = await openTile(host)
    await press(buttonIn(tile, 'split', 1))
    await press(buttonIn(tile, 'confirm-split'))
    await land()
    const refusal = () =>
      tile.querySelector('.match-marks > [role="alert"]')?.textContent ?? null
    const drawn = refusal()
    await act(async () => {
      tile.querySelector<HTMLButtonElement>('.panel-open')?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    const closed = tile.querySelector('.tile-panel')
    await openTile(host)
    expect([drawn, closed, refusal(), noticesOf(host)]).toEqual([
      REFUSED,
      null,
      null,
      [],
    ])
  })

  /**
   * `kind`'s press on volume 1's marks sent, a Split of en-fan or an Undo of
   * the Split keeping it apart from volume 5, its answer held until `settle`
   * ends it with `REFUSED`.
   */
  const sentAndHeld = async (kind: 'split' | 'undo') => {
    const split = deferred<matches.SplitAnswer>()
    const undo = deferred<matches.UndoAnswer>()
    vi.mocked(matches.splitMatch).mockReturnValue(split.promise)
    vi.mocked(matches.undoSplit).mockReturnValue(undo.promise)
    if (kind === 'undo') {
      serveDetail(
        detail({ kept_apart: [keptFrom(9, 'Go-Toubun no Hanayome', 5)] }),
      )
    }
    const host = await admin()
    const tile = await openTile(host)
    if (kind === 'split') {
      await press(buttonIn(tile, 'split', 1))
      await press(buttonIn(tile, 'confirm-split'))
    } else {
      await press(buttonIn(tile, 'undo-split'))
    }
    const refused = new Error(
      `/api/library/matches/7/${kind}: 409 ${JSON.stringify({ error: REFUSED })}`,
    )
    const settle = async () => {
      await act(async () => {
        if (kind === 'split') split.reject(refused)
        else undo.reject(refused)
        await Promise.resolve()
      })
      await land()
    }
    const refusal = () =>
      tile.querySelector('.match-marks > [role="alert"]')?.textContent ?? null
    return { host, tile, settle, refusal }
  }

  it.each([
    [
      'split',
      `en-fan was not split off Go-Toubun no Hanayome v01 (${REFUSED}).`,
    ],
    [
      'undo',
      `The Split on Go-Toubun no Hanayome v01 was not undone (${REFUSED}).`,
    ],
  ] as const)(
    'says a refused %s that lands while its panel is closed once, at the head of the page: opened again, the panel shows none',
    async (kind, said) => {
      const { host, tile, settle, refusal } = await sentAndHeld(kind)
      await act(async () => {
        tile.querySelector<HTMLButtonElement>('.panel-open')?.click()
        await Promise.resolve()
        await Promise.resolve()
      })
      const closed = tile.querySelector('.tile-panel')
      const before = noticesOf(host)
      await settle()
      const landed = noticesOf(host)
      await openTile(host)
      expect([closed, before, landed, refusal(), noticesOf(host)]).toEqual([
        null,
        [],
        [said],
        null,
        [said],
      ])
    },
  )

  it.each(['split', 'undo'] as const)(
    'draws a refused %s that lands while its panel is open in the panel alone, as no notice',
    async (kind) => {
      const { host, settle, refusal } = await sentAndHeld(kind)
      await settle()
      expect([refusal(), noticesOf(host)]).toEqual([REFUSED, []])
    },
  )

  it('says why where the detail is drawn, and draws no mark, when the read after a Split fails', async () => {
    vi.mocked(matches.splitMatch).mockResolvedValue({
      split: [7],
      derive: emptyDerive,
    })
    const tile = await openTile(await admin())
    await press(buttonIn(tile, 'split', 1))
    answer = () =>
      Promise.reject(new Error('/api/library/works/gotoubun-v01: 500 boom'))
    await press(buttonIn(tile, 'confirm-split'))
    await land()
    expect(tile.querySelector('.alignment-panel')?.textContent).toContain('500')
    expect(tile.querySelector('.match-marks')).toBeNull()
  })
})

describe('Series, a volume’s copies', () => {
  /** Four digests, each a copy's own, so a press naming another's is seen. */
  const SHOWN = 'a0'.repeat(32)
  const BY_NAME = 'b0'.repeat(32)
  const BY_CONTENT = 'c0'.repeat(32)
  const WITH_SET = 'd0'.repeat(32)
  const copy = (
    over: Pick<library.CopyCard, 'sha256' | 'path'> & Partial<library.CopyCard>,
  ): library.CopyCard => ({
    pages: 180,
    height: 1600,
    shown: false,
    chapter: false,
    how: 'name',
    pair: null,
    placed: null,
    picked: false,
    ...over,
  })
  /**
   * raw's copies as the work's read sends them: the shown one, shown by its
   * height, then a spare by name, one by content its own pair scored, one its
   * set brought, and the shown copy's bytes under another path. Each has its
   * own pages and height, so a field drawn from another row is seen.
   */
  const rawCopies = (): library.CopyCard[] => [
    copy({
      sha256: SHOWN,
      path: '/srv/manga/Raw/Gotoubun/Gotoubun v01.cbz',
      pages: 192,
      height: 1600,
      shown: true,
      shown_by: 'height',
    }),
    copy({
      sha256: BY_NAME,
      path: '/srv/manga/Raw/Gotoubun (2)/Gotoubun v01.cbz',
      pages: 190,
      height: 1200,
    }),
    copy({
      sha256: BY_CONTENT,
      path: '/srv/manga/Fan/Gotoubun 01.cbz',
      pages: 188,
      height: null,
      how: 'content',
      pair: { id: 12, score: 0.97 },
    }),
    copy({
      sha256: WITH_SET,
      path: '/srv/manga/Fan/Gotoubun 01 extras.cbz',
      pages: 6,
      height: 1400,
      how: 'content',
    }),
    copy({
      sha256: SHOWN,
      path: '/srv/backup/Gotoubun v01.cbz',
      pages: 192,
      height: 1600,
      how: 'bytes',
    }),
  ]
  /** Volume 1's own read: raw holding the copies given, en holding none. */
  const detail = (raw = rawCopies()): library.WorkDetail => ({
    ...work({
      editions: [
        edition({ copies: raw }),
        edition({ key: 'en', label: 'English' }),
      ],
    }),
    // In a series, so a Split's question calls the work a volume.
    series: { id: 7, title: 'Go-Toubun no Hanayome' },
    alignments: [],
    kept_apart: [],
  })
  const REFUSED =
    'a scan or another library job is running; show this copy again once it has finished'

  /** Volume 1 answers `first`, volume 3 its own. */
  const serveDetail = (first: library.WorkDetail) => {
    vi.mocked(library.work).mockImplementation((slug) =>
      slug === 'gotoubun-v01'
        ? Promise.resolve(first)
        : Promise.resolve({
            ...work({ id: 2, slug: 'gotoubun-v03', volume: 3 }),
            alignments: [],
            series: null,
          }),
    )
  }

  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [work({ editions: [edition(), edition({ key: 'en' })] })],
    })
    serveDetail(detail())
  })

  const admin = () => settleWith({ panel: 'button' }, who({ admin: true }))

  /** Edition `key`'s group of copies in the open panel, found by its legend. */
  const listOf = (tile: Element, key = 'raw') =>
    [...tile.querySelectorAll('fieldset.copies')].find(
      (group) =>
        group.querySelector(':scope > legend')?.textContent ===
        `Copies of ${key}`,
    )
  /** The state of `row`'s radio: `checked`, `free`, or `none` where it offers none. */
  const stateOf = (row: Element) => {
    const radio = row.querySelector<HTMLInputElement>('input[type="radio"]')
    if (radio === null) return 'none'
    return radio.checked ? 'checked' : 'free'
  }
  /**
   * Each copy of edition `key`, in the order drawn: its path, its pages,
   * height and whether it is shown and why, how it was found, and its radio.
   */
  const copiesIn = (tile: Element, key = 'raw') =>
    [...(listOf(tile, key)?.querySelectorAll('li.copy') ?? [])].map((row) => [
      row.querySelector('.copy-path')?.textContent,
      row.querySelector('.copy-facts')?.textContent,
      row.querySelector('.copy-how')?.textContent,
      stateOf(row),
    ])
  /** Row `index` of the group named `legend`. */
  const rowOf = (tile: Element, index: number, key = 'raw') => {
    const found = listOf(tile, key)?.querySelectorAll('li.copy')[index]
    if (found === undefined) throw new Error(`no copy ${index}`)
    return found
  }
  /** The radio of row `index` of edition `key`'s group. */
  const radioOf = (tile: Element, index: number, key = 'raw') => {
    const found = rowOf(tile, index, key).querySelector<HTMLInputElement>(
      'input[type="radio"]',
    )
    if (found === null) throw new Error(`no radio on copy ${index}`)
    return found
  }
  /** Edition `key`'s Automatic radio and its label's words. */
  const automaticOf = (tile: Element, key = 'raw') => {
    const label = listOf(tile, key)?.querySelector('.copy-automatic')
    const radio = label?.querySelector<HTMLInputElement>('input[type="radio"]')
    if (label == null || radio == null)
      throw new Error(`no Automatic in ${key}'s copies`)
    return { radio, words: label.textContent }
  }
  /** Whatever button a group of copies draws: none, as a choice applies at once. */
  const buttonsIn = (tile: Element) =>
    [...tile.querySelectorAll('fieldset.copies button')].map(
      (b) => b.textContent,
    )
  /** The digest of the copy checked in edition `key`'s group, or Automatic's value. */
  const checkedIn = (tile: Element, key = 'raw') =>
    listOf(tile, key)?.querySelector<HTMLInputElement>(
      'input[type="radio"]:checked',
    )?.value
  /**
   * raw's copies once a pick shows the copy `digest`: it first, picked, the
   * others spares, and the shown copy named as the automatic order's.
   */
  const pickedOf = (digest: string): library.WorkDetail => {
    const all = rawCopies().filter((c) => c.how !== 'bytes')
    const chosen = all.find((c) => c.sha256 === digest) as library.CopyCard
    return {
      ...detail(),
      editions: [
        edition({
          automatic: SHOWN,
          copies: [
            { ...chosen, shown: true, shown_by: 'pick', picked: true },
            ...all
              .filter((c) => c !== chosen)
              .map((c) => ({ ...c, shown: false, shown_by: undefined })),
          ],
        }),
        edition({ key: 'en', label: 'English' }),
      ],
    }
  }
  /** Every pick and drop sent so far. */
  const sentPicks = () => [
    ...vi.mocked(copies.pickCopy).mock.calls.map((call) => ['pick', ...call]),
    ...vi
      .mocked(copies.unpickCopy)
      .mock.calls.map((call) => ['unpick', ...call]),
  ]

  it('draws an administrator the copies of an edition holding spares as one radio group: Automatic first, naming the copy it shows, then each copy with its own path, pages, height, why it is shown or that it is spare, and how it was found', async () => {
    const tile = await openTile(await admin())
    const group = listOf(tile)
    expect(group?.tagName).toBe('FIELDSET')
    expect(copiesIn(tile)).toEqual([
      [
        '/srv/manga/Raw/Gotoubun/Gotoubun v01.cbz',
        '192 pages · 1600 px · Shown: tallest pages',
        'Found by its name',
        'free',
      ],
      [
        '/srv/manga/Raw/Gotoubun (2)/Gotoubun v01.cbz',
        '190 pages · 1200 px · Spare',
        'Found by its name',
        'free',
      ],
      [
        '/srv/manga/Fan/Gotoubun 01.cbz',
        '188 pages · height unknown · Spare',
        'Matched by content · 0.97',
        'free',
      ],
      [
        '/srv/manga/Fan/Gotoubun 01 extras.cbz',
        '6 pages · 1400 px · Spare',
        'Came in with its set',
        'free',
      ],
      // The shown copy's bytes again: picking them is picking that copy.
      [
        '/srv/backup/Gotoubun v01.cbz',
        '192 pages · 1600 px · Spare',
        'Same bytes as the shown copy',
        'none',
      ],
    ])
    // No pick, so Automatic is the stored state; its copy is named by as
    // much of its path as tells it from the other copies.
    const automatic = automaticOf(tile)
    expect(automatic.radio.checked).toBe(true)
    expect(automatic.words).toBe('Automatic (picks Gotoubun/Gotoubun v01)')
    // One group: every radio shares one name.
    const names = new Set(
      [...(group?.querySelectorAll('input[type="radio"]') ?? [])].map((radio) =>
        radio.getAttribute('name'),
      ),
    )
    expect(names.size).toBe(1)
    // A copy's radio is named by its path, and its facts describe it.
    const radio = radioOf(tile, 1)
    expect(
      document.getElementById(radio.getAttribute('aria-labelledby') ?? '')
        ?.textContent,
    ).toBe('/srv/manga/Raw/Gotoubun (2)/Gotoubun v01.cbz')
    expect(
      (radio.getAttribute('aria-describedby') ?? '')
        .split(' ')
        .map((id) => document.getElementById(id)?.textContent),
    ).toEqual(['190 pages · 1200 px · Spare', 'Found by its name'])
    expect(buttonsIn(tile)).toEqual([])
    // en holds no spare, so it has no group.
    expect(
      [...tile.querySelectorAll('fieldset.copies > legend')].map(
        (legend) => legend.textContent,
      ),
    ).toEqual(['Copies of raw'])
  })

  it('says a chapter its pages placed is placed by its pages, with the C of its pair to two decimals, and one no pair placed is found by its name', async () => {
    const at = (name: string) => `/srv/manga/Raw/Gotoubun/${name}.cbz`
    serveDetail(
      detail([
        rawCopies()[0],
        copy({
          sha256: 'e1'.repeat(32),
          path: at('Gotoubun - c001'),
          chapter: true,
          placed: { id: 31, c: 0.95 },
        }),
        copy({
          sha256: 'e2'.repeat(32),
          path: at('Gotoubun - c002'),
          chapter: true,
          placed: { id: 32, c: 0.9 },
        }),
        copy({
          sha256: 'e3'.repeat(32),
          path: at('Gotoubun v01 c003'),
          chapter: true,
        }),
      ]),
    )
    const tile = await openTile(await admin())
    expect(copiesIn(tile).map(([path, , how]) => [path, how])).toEqual([
      [at('Gotoubun v01'), 'Found by its name'],
      [at('Gotoubun - c001'), 'Placed by its pages · 0.95'],
      [at('Gotoubun - c002'), 'Placed by its pages · 0.90'],
      [at('Gotoubun v01 c003'), 'Found by its name'],
    ])
  })

  it('lists an edition of chapters holding no spare under its key with no choice, each chapter saying how it came, while an edition holding a spare keeps its choice', async () => {
    const at = (name: string) => `/srv/manga/Chapters/Gotoubun/${name}.cbz`
    const read = detail()
    read.editions = [
      ...read.editions,
      edition({
        key: 'chapters',
        label: 'Chapters',
        copies: [
          copy({
            sha256: 'e1'.repeat(32),
            path: at('Gotoubun - c001'),
            shown: true,
            chapter: true,
            placed: { id: 31, c: 0.95 },
          }),
          copy({
            sha256: 'e2'.repeat(32),
            path: at('Gotoubun v01 c002'),
            pages: 24,
            height: null,
            shown: true,
            shown_by: 'name',
            chapter: true,
          }),
        ],
      }),
    ]
    serveDetail(read)
    const tile = await openTile(await admin())
    expect(
      [...tile.querySelectorAll('fieldset.copies > legend')].map(
        (legend) => legend.textContent,
      ),
    ).toEqual(['Copies of raw', 'Chapters in chapters'])
    const list = [...tile.querySelectorAll('fieldset.copies')].find(
      (group) =>
        group.querySelector(':scope > legend')?.textContent ===
        'Chapters in chapters',
    )
    expect(
      [...(list?.querySelectorAll('li.copy') ?? [])].map((row) => [
        row.querySelector('.copy-path')?.textContent,
        row.querySelector('.copy-facts')?.textContent,
        row.querySelector('.copy-how')?.textContent,
      ]),
    ).toEqual([
      [
        at('Gotoubun - c001'),
        '180 pages · 1600 px · Shown',
        'Placed by its pages · 0.95',
      ],
      [
        at('Gotoubun v01 c002'),
        '24 pages · height unknown · Shown: first by name',
        'Found by its name',
      ],
    ])
    // No choice at all: no radio, no Automatic, nothing to press.
    expect(list?.querySelectorAll('input, button')).toHaveLength(0)
    expect(list?.textContent).not.toContain('Automatic')
    expect(copyGroupOf(read.editions, 'copies:chapters')).toBeUndefined()
    // raw holds spares, so its group is drawn as before.
    expect(copiesIn(tile).map(([, , , radio]) => radio)).toEqual([
      'free',
      'free',
      'free',
      'free',
      'none',
    ])
    expect(automaticOf(tile).radio.checked).toBe(true)
    expect(
      copyGroupOf(read.editions, 'copies:raw')?.offered.map((o) => o.sha256),
    ).toEqual([SHOWN, BY_NAME, BY_CONTENT, WITH_SET])
  })

  it.each([
    ['pick', 'Shown: picked by hand'],
    ['height', 'Shown: tallest pages'],
    ['pages', 'Shown: most pages'],
    ['name', 'Shown: first by name'],
    [null, 'Shown'],
  ] as const)(
    'says a copy shown by %s is shown, in its own words',
    async (why, words) => {
      serveDetail(
        detail([
          copy({ sha256: SHOWN, path: '/a.cbz', shown: true, shown_by: why }),
          copy({ sha256: BY_NAME, path: '/b.cbz' }),
        ]),
      )
      const tile = await openTile(await admin())
      expect(rowOf(tile, 0).querySelector('.copy-facts')?.textContent).toBe(
        `180 pages · 1600 px · ${words}`,
      )
    },
  )

  it('shows a reader no copy and no choice, though the volume’s read carried them', async () => {
    const tile = await openTile(
      await settleWith({ panel: 'button' }, who({ admin: false })),
    )
    // Read and drawn, so nothing below is missing for want of a read.
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    expect(tile.querySelector('.alignment-panel')?.textContent).toBe(
      'No alignment recorded.',
    )
    expect(tile.querySelector('.copies')).toBeNull()
    expect(tile.querySelector('.tile-panel input[type="radio"]')).toBeNull()
    expect(tile.querySelector('.tile-panel fieldset')).toBeNull()
    expect(tile.querySelector('.tile-panel')?.textContent).not.toContain(
      '/srv/',
    )
  })

  it('offers a pick on the volume file and none on its chapter copy', async () => {
    const volume = rawCopies()[0]
    const chapter = {
      ...copy({
        sha256: BY_NAME,
        path: '/srv/manga/Raw/Gotoubun/Gotoubun v01 c09.cbz',
      }),
      chapter: true,
    }
    serveDetail(detail([volume, chapter]))

    const tile = await openTile(await admin())

    expect(stateOf(rowOf(tile, 0))).toBe('free')
    expect(stateOf(rowOf(tile, 1))).toBe('none')
  })

  it('sends the pick of a copy clicked at once, its own digest with the work and its edition, busy while out, draws no button, and keeps focus on its radio through the answer', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    const tile = await openTile(await admin())
    const radio = radioOf(tile, 1)
    radio.focus()
    await press(radio)
    expect(sentPicks()).toEqual([['pick', BY_NAME, 'gotoubun-v01', 'raw']])
    expect(checkedIn(tile)).toBe(BY_NAME)
    expect(listOf(tile)?.getAttribute('aria-busy')).toBe('true')
    expect(buttonsIn(tile)).toEqual([])
    expect(document.activeElement).toBe(radio)

    // The derive shows the copy picked, and makes the one shown a spare.
    vi.mocked(library.oneSeries).mockClear()
    vi.mocked(library.work).mockClear()
    serveDetail(pickedOf(BY_NAME))
    picked.resolve({ derive: emptyDerive })
    await land()
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    expect(copiesIn(tile).map((row) => [row[0], row[1], row[3]])).toEqual([
      [
        '/srv/manga/Raw/Gotoubun (2)/Gotoubun v01.cbz',
        '190 pages · 1200 px · Shown: picked by hand',
        'checked',
      ],
      [
        '/srv/manga/Raw/Gotoubun/Gotoubun v01.cbz',
        '192 pages · 1600 px · Spare',
        'free',
      ],
      [
        '/srv/manga/Fan/Gotoubun 01.cbz',
        '188 pages · height unknown · Spare',
        'free',
      ],
      [
        '/srv/manga/Fan/Gotoubun 01 extras.cbz',
        '6 pages · 1400 px · Spare',
        'free',
      ],
    ])
    expect(automaticOf(tile).words).toBe(
      'Automatic (picks Gotoubun/Gotoubun v01)',
    )
    expect(listOf(tile)?.getAttribute('aria-busy')).toBe('false')
    expect(document.activeElement).toBe(radioOf(tile, 0))
    expect(sentPicks()).toHaveLength(1)
  })

  it('hands the copy back to the automatic pick at once when Automatic is chosen, by dropping the stored pick’s digest, and keeps focus on Automatic', async () => {
    const unpicked = deferred<copies.PickAnswer>()
    vi.mocked(copies.unpickCopy).mockReturnValue(unpicked.promise)
    serveDetail(pickedOf(BY_NAME))
    const tile = await openTile(await admin())
    expect(checkedIn(tile)).toBe(BY_NAME)
    const automatic = automaticOf(tile).radio
    automatic.focus()
    await press(automatic)
    expect(sentPicks()).toEqual([['unpick', BY_NAME]])
    expect(buttonsIn(tile)).toEqual([])

    vi.mocked(library.work).mockClear()
    serveDetail(detail())
    unpicked.resolve({ derive: emptyDerive })
    await land()
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    expect(checkedIn(tile)).toBe('automatic')
    expect(document.activeElement).toBe(automaticOf(tile).radio)
    expect(sentPicks()).toHaveLength(1)
  })

  it('clears an old chapter pick through Automatic even though the chapter has no radio', async () => {
    const unpicked = deferred<copies.PickAnswer>()
    vi.mocked(copies.unpickCopy).mockReturnValue(unpicked.promise)
    serveDetail(
      detail(
        rawCopies().map((c) =>
          c.sha256 === BY_NAME ? { ...c, chapter: true, picked: true } : c,
        ),
      ),
    )
    const tile = await openTile(await admin())
    expect(stateOf(rowOf(tile, 1))).toBe('none')
    expect(automaticOf(tile).radio.checked).toBe(false)

    await press(automaticOf(tile).radio)
    expect(sentPicks()).toEqual([['unpick', BY_NAME]])

    serveDetail(detail())
    unpicked.resolve({ derive: emptyDerive })
    await land()
    expect(automaticOf(tile).radio.checked).toBe(true)
    expect(sentPicks()).toEqual([['unpick', BY_NAME]])
  })

  it('sends one pick at a time, and of the choices made while one is out only the latest, once it has answered, so the stored state ends at the last choice', async () => {
    const first = deferred<copies.PickAnswer>()
    const second = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(second.promise)
    const tile = await openTile(await admin())
    await press(radioOf(tile, 1))
    await press(radioOf(tile, 2))
    await press(radioOf(tile, 3))
    // One out: the later choices are drawn and wait.
    expect(sentPicks()).toEqual([['pick', BY_NAME, 'gotoubun-v01', 'raw']])
    expect(checkedIn(tile)).toBe(WITH_SET)

    serveDetail(pickedOf(BY_NAME))
    first.resolve({ derive: emptyDerive })
    await land()
    expect(sentPicks()).toEqual([
      ['pick', BY_NAME, 'gotoubun-v01', 'raw'],
      ['pick', WITH_SET, 'gotoubun-v01', 'raw'],
    ])
    expect(checkedIn(tile)).toBe(WITH_SET)

    serveDetail(pickedOf(WITH_SET))
    second.resolve({ derive: emptyDerive })
    await land()
    expect(sentPicks()).toHaveLength(2)
    expect(checkedIn(tile)).toBe(WITH_SET)
    expect(copiesIn(tile)[0][3]).toBe('checked')
    expect(copiesIn(tile)[0][0]).toBe('/srv/manga/Fan/Gotoubun 01 extras.cbz')
  })

  it('offers no Split on any copy’s row, a copy by content keeping its score, and draws each copy’s first page, lazily, the shown copy’s too', async () => {
    const tile = await openTile(await admin())
    expect(listOf(tile)?.querySelector('button[name="split"]')).toBeNull()
    expect(
      [...(listOf(tile)?.querySelectorAll('li.copy') ?? [])].map((row) => {
        const thumb = row.querySelector('img.copy-thumb')
        return [thumb?.getAttribute('src'), thumb?.getAttribute('loading')]
      }),
    ).toEqual(
      [SHOWN, BY_NAME, BY_CONTENT, WITH_SET, SHOWN].map((digest) => [
        `/api/library/copies/${digest}/thumb`,
        'lazy',
      ]),
    )
  })

  it('keeps one Split per linked edition, on its mark: by its own pair where a copy row carries that pair too, and by its content copy’s pair where the edition has no mark of its own', async () => {
    serveDetail({
      ...detail(),
      editions: [
        edition({
          key: 'en',
          label: 'English',
          matched: { id: 5, score: 0.93 },
          copies: [
            copy({
              sha256: SHOWN,
              path: '/srv/manga/En/Gotoubun v01.cbz',
              shown: true,
              shown_by: 'pages',
              how: 'content',
              pair: { id: 5, score: 0.93 },
            }),
            copy({
              sha256: BY_NAME,
              path: '/srv/manga/En (2)/Gotoubun v01.cbz',
              how: 'content',
              pair: { id: 6, score: 0.9 },
            }),
          ],
        }),
        edition({
          key: 'ja',
          label: 'Raw',
          matched: null,
          copies: [
            copy({
              sha256: BY_CONTENT,
              path: '/srv/manga/Raw/Gotoubun v01.cbz',
              shown: true,
              shown_by: 'height',
            }),
            copy({
              sha256: WITH_SET,
              path: '/srv/manga/Raw Spelled/Gotoubun 01.cbz',
              how: 'content',
              pair: { id: 9, score: 0.97 },
            }),
          ],
        }),
        edition({ key: 'raw', label: 'Plain', matched: null }),
      ],
    })
    const tile = await openTile(await admin())
    expect(
      [...tile.querySelectorAll('.match-marks li > .mark')].map((mark) => [
        mark.querySelector(':scope > p')?.textContent,
        mark.querySelector(':scope > button')?.textContent,
      ]),
    ).toEqual([
      ['en matched by content · 0.93', 'Split…'],
      ['ja matched by content · 0.97', 'Split…'],
    ])
    expect(
      [
        ...tile.querySelectorAll<HTMLButtonElement>(
          '.match-marks button[name="split"]',
        ),
      ].map((b) => b.dataset.pair),
    ).toEqual(['5', '9'])
    expect(copiesIn(tile, 'en').map((row) => [row[2], row[3]])).toEqual([
      ['Matched by content · 0.93', 'free'],
      ['Matched by content · 0.90', 'free'],
    ])
    expect(copiesIn(tile, 'ja').map((row) => [row[2], row[3]])).toEqual([
      ['Found by its name', 'free'],
      ['Matched by content · 0.97', 'free'],
    ])
  })

  it('asks before a Split of an edition holding copies, naming how many files go back, and splits the edition’s pair', async () => {
    vi.mocked(matches.splitMatch).mockResolvedValue({
      split: [12],
      derive: emptyDerive,
    })
    serveDetail({
      ...detail(),
      editions: [
        edition({ matched: { id: 12, score: 0.97 }, copies: rawCopies() }),
        edition({ key: 'en', label: 'English' }),
      ],
    })
    const tile = await openTile(await admin())
    const split = tile.querySelector<HTMLButtonElement>(
      '.match-marks li > .mark > button[name="split"]',
    )
    if (split === null) throw new Error('no Split… on raw’s mark')
    await press(split)
    const question = tile.querySelector(
      '.match-marks [role="group"].split-confirm',
    )
    expect(question?.getAttribute('aria-label')).toBe(
      'Split raw off this volume',
    )
    expect(question?.querySelector('p')?.textContent).toBe(
      'Split raw off this volume? Its 5 files go back to where their names put them, unless they match another book or volume.',
    )
    expect(
      [...(question?.querySelectorAll('button') ?? [])].map(
        (b) => b.textContent,
      ),
    ).toEqual(['Split raw', 'Cancel'])
    expect(vi.mocked(matches.splitMatch)).not.toHaveBeenCalled()
    await press(
      question?.querySelector('button[name="confirm-split"]') as Element,
    )
    await land()
    expect(vi.mocked(matches.splitMatch).mock.calls).toEqual([
      [12, 'gotoubun-v01', 'raw'],
    ])
  })

  it('draws a refused pick as the server’s sentence, returns the group to the stored state, and sends again when chosen again', async () => {
    vi.mocked(copies.pickCopy).mockRejectedValue(
      new Error(
        `/api/library/copies/${BY_NAME}/pick: 409 ${JSON.stringify({ error: REFUSED })}`,
      ),
    )
    const tile = await openTile(await admin())
    await press(radioOf(tile, 1))
    await land()
    expect(
      tile.querySelector('.match-marks > [role="alert"]')?.textContent,
    ).toBe(REFUSED)
    expect(checkedIn(tile)).toBe('automatic')
    expect(listOf(tile)?.getAttribute('aria-busy')).toBe('false')
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    await press(radioOf(tile, 1))
    await land()
    expect(vi.mocked(copies.pickCopy)).toHaveBeenCalledTimes(2)
  })

  it('reads another volume’s open panel again once a pick in this one answers, drawing what it showed until that read lands', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({ editions: [edition(), edition({ key: 'en' })] }),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          volume: 3,
          title: 'Go-Toubun no Hanayome v03',
        }),
      ],
    })
    const host = await admin()
    await press(radioOf(await openTile(host, 0), 1))
    const third = await openTile(host, 1)
    // Volume 3 read after the pick holds copies, so its answer drawn is seen.
    const again = deferred<library.WorkDetail>()
    vi.mocked(library.work).mockImplementation((slug) =>
      slug === 'gotoubun-v01'
        ? Promise.resolve(pickedOf(BY_NAME))
        : again.promise,
    )
    const readsOf3 = () =>
      vi.mocked(library.work).mock.calls.filter(([s]) => s === 'gotoubun-v03')
        .length
    /** Volume 3's reads, whether its panel says "Reading…", whether it lists copies. */
    const drawn = () => [
      readsOf3(),
      third.querySelector('.tile-panel .alignment-panel')?.textContent ===
        'Reading…',
      listOf(third) !== undefined,
    ]
    const opened = drawn()
    await act(async () => {
      picked.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    const waiting = drawn()
    await act(async () => {
      again.resolve({
        ...work({
          id: 2,
          slug: 'gotoubun-v03',
          volume: 3,
          editions: [
            edition({ copies: rawCopies() }),
            edition({ key: 'en', label: 'English' }),
          ],
        }),
        alignments: [],
        series: null,
      })
      await Promise.resolve()
    })
    await land()
    expect([opened, waiting, drawn()]).toEqual([
      [1, false, false],
      [2, false, false],
      [2, false, true],
    ])
  })

  it('draws the newest read of another volume’s open panel: the read its open sent, landing after the read once a pick in this one answers, draws nothing', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({ editions: [edition(), edition({ key: 'en' })] }),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          volume: 3,
          title: 'Go-Toubun no Hanayome v03',
        }),
      ],
    })
    const host = await admin()
    await press(radioOf(await openTile(host, 0), 1))
    // Volume 3's first read, sent as its panel opens, is held past its
    // second: the first holds no copies and the second does, so which drew
    // last is seen.
    const first = deferred<library.WorkDetail>()
    const again = deferred<library.WorkDetail>()
    let reads3 = 0
    vi.mocked(library.work).mockImplementation((slug) => {
      if (slug === 'gotoubun-v01') return Promise.resolve(pickedOf(BY_NAME))
      reads3 += 1
      return reads3 === 1 ? first.promise : again.promise
    })
    const third = await openTile(host, 1)
    await act(async () => {
      picked.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    await act(async () => {
      again.resolve({
        ...work({
          id: 2,
          slug: 'gotoubun-v03',
          volume: 3,
          editions: [
            edition({ copies: rawCopies() }),
            edition({ key: 'en', label: 'English' }),
          ],
        }),
        alignments: [],
        series: null,
      })
      await Promise.resolve()
    })
    await land()
    const afterReread = listOf(third) !== undefined
    await act(async () => {
      first.resolve({
        ...work({ id: 2, slug: 'gotoubun-v03', volume: 3 }),
        alignments: [],
        series: null,
      })
      await Promise.resolve()
    })
    await land()
    expect([reads3, afterReread, listOf(third) !== undefined]).toEqual([
      2,
      true,
      true,
    ])
  })

  /** The series as listed with volume 3 beside volume 1. */
  const listTwo = () =>
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work({ editions: [edition(), edition({ key: 'en' })] }),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          volume: 3,
          title: 'Go-Toubun no Hanayome v03',
        }),
      ],
    })
  /** Volume 3's read: raw holding copies where `withCopies`, else none. */
  const readOf3 = (withCopies: boolean): library.WorkDetail => ({
    ...work({
      id: 2,
      slug: 'gotoubun-v03',
      volume: 3,
      ...(withCopies
        ? {
            editions: [
              edition({ copies: rawCopies() }),
              edition({ key: 'en', label: 'English' }),
            ],
          }
        : {}),
    }),
    alignments: [],
    series: null,
  })
  /** Closes `tile`'s panel by its `i`; answers what the tile then draws of it. */
  const closeTile = async (tile: Element) => {
    await act(async () => {
      tile.querySelector<HTMLButtonElement>('.panel-open')?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    return tile.querySelector('.tile-panel')
  }

  it('draws nothing of a read that a volume’s panel, closed again, sent before a pick in another answered: opened again, the panel reads again and draws the new detail', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    listTwo()
    const host = await admin()
    await press(radioOf(await openTile(host, 0), 1))
    // Volume 3's read sent as its panel opens, before the pick's derive,
    // holds no copies; any read after holds them.
    const before = deferred<library.WorkDetail>()
    let reads3 = 0
    vi.mocked(library.work).mockImplementation((slug) => {
      if (slug === 'gotoubun-v01') return Promise.resolve(pickedOf(BY_NAME))
      reads3 += 1
      return reads3 === 1 ? before.promise : Promise.resolve(readOf3(true))
    })
    const third = await openTile(host, 1)
    const closed = await closeTile(third)
    await act(async () => {
      picked.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    await act(async () => {
      before.resolve(readOf3(false))
      await Promise.resolve()
    })
    await land()
    await openTile(host, 1)
    await land()
    expect([closed, reads3, listOf(third) !== undefined]).toEqual([
      null,
      2,
      true,
    ])
  })

  it('reads again a volume’s panel opened again while the read it sent before a pick in another answered is still out: that read, landing after, draws nothing, and the panel closed and opened again sends no third', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    listTwo()
    const host = await admin()
    await press(radioOf(await openTile(host, 0), 1))
    const before = deferred<library.WorkDetail>()
    const after = deferred<library.WorkDetail>()
    let reads3 = 0
    vi.mocked(library.work).mockImplementation((slug) => {
      if (slug === 'gotoubun-v01') return Promise.resolve(pickedOf(BY_NAME))
      reads3 += 1
      if (reads3 === 1) return before.promise
      return reads3 === 2 ? after.promise : Promise.resolve(readOf3(true))
    })
    const third = await openTile(host, 1)
    await closeTile(third)
    await act(async () => {
      picked.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    await openTile(host, 1)
    const opened = reads3
    await act(async () => {
      before.resolve(readOf3(false))
      await Promise.resolve()
    })
    await land()
    await closeTile(third)
    await openTile(host, 1)
    const reopened = reads3
    await act(async () => {
      after.resolve(readOf3(true))
      await Promise.resolve()
    })
    await land()
    expect([opened, reopened, listOf(third) !== undefined]).toEqual([
      2,
      2,
      true,
    ])
  })

  it('draws nothing of a volume’s read once its own pick answered that lands after a pick in another volume has answered: its panel opened again reads again and draws the stored state', async () => {
    const picked = deferred<copies.PickAnswer>()
    const pickedThere = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy)
      .mockReturnValueOnce(picked.promise)
      .mockReturnValueOnce(pickedThere.promise)
    listTwo()
    const host = await admin()
    const first = await openTile(host, 0)
    await press(radioOf(first, 1))
    // Volume 1's read once its pick answers is held past volume 3's pick and
    // shows the pick; the read after shows the stored state.
    const reread = deferred<library.WorkDetail>()
    let reads1 = 0
    vi.mocked(library.work).mockImplementation((slug) => {
      if (slug === 'gotoubun-v03') return Promise.resolve(readOf3(true))
      reads1 += 1
      return reads1 === 1 ? reread.promise : Promise.resolve(detail())
    })
    const third = await openTile(host, 1)
    await land()
    await act(async () => {
      picked.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    await press(radioOf(third, 1))
    await act(async () => {
      pickedThere.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    await act(async () => {
      reread.resolve(pickedOf(BY_NAME))
      await Promise.resolve()
    })
    await land()
    await openTile(host, 0)
    await land()
    expect([reads1, checkedIn(first)]).toEqual([2, 'automatic'])
  })

  /** The refusal drawn under `tile`'s marks, or null. */
  const refusalIn = (tile: Element) =>
    tile.querySelector('.match-marks > [role="alert"]')?.textContent ?? null

  it('sends a choice held behind a volume’s pick, its panel closed, against a read sent once a pick in another has dropped its detail: the choice goes as that read lands, and the panel opened again draws it', async () => {
    const picked = deferred<copies.PickAnswer>()
    const pickedThere = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy)
      .mockReturnValueOnce(picked.promise)
      .mockReturnValueOnce(pickedThere.promise)
      .mockResolvedValue({ derive: emptyDerive })
    listTwo()
    const host = await admin()
    const first = await openTile(host, 0)
    await press(radioOf(first, 1))
    await press(radioOf(first, 2))
    const held = checkedIn(first)
    // Volume 1's read once its pick answers is held past volume 3's pick, and
    // so is the read after it. A read shows BY_CONTENT picked only once its
    // pick has been sent, so the panel draws the choice only if it went.
    const reread = deferred<library.WorkDetail>()
    const after = deferred<library.WorkDetail>()
    let reads1 = 0
    vi.mocked(library.work).mockImplementation((slug) => {
      if (slug === 'gotoubun-v03') return Promise.resolve(readOf3(true))
      reads1 += 1
      if (reads1 === 1) return reread.promise
      if (reads1 === 2) return after.promise
      const sent = sentPicks().some(([, digest]) => digest === BY_CONTENT)
      return Promise.resolve(pickedOf(sent ? BY_CONTENT : BY_NAME))
    })
    const third = await openTile(host, 1)
    await land()
    await act(async () => {
      picked.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    await press(radioOf(third, 1))
    await act(async () => {
      pickedThere.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    await act(async () => {
      reread.resolve(pickedOf(BY_NAME))
      await Promise.resolve()
    })
    await land()
    const sentBefore = sentPicks()
    const readsBefore = reads1
    await act(async () => {
      after.resolve(pickedOf(BY_NAME))
      await Promise.resolve()
    })
    await land()
    const sentAfter = sentPicks()
    const alerts = [...host.querySelectorAll('[role="alert"]')].map(
      (n) => n.textContent,
    )
    await openTile(host, 0)
    await land()
    expect([
      held,
      sentBefore,
      readsBefore,
      sentAfter,
      alerts,
      reads1,
      checkedIn(first),
      refusalIn(first),
    ]).toEqual([
      BY_CONTENT,
      [
        ['pick', BY_NAME, 'gotoubun-v01', 'raw'],
        ['pick', BY_NAME, 'gotoubun-v03', 'raw'],
      ],
      2,
      [
        ['pick', BY_NAME, 'gotoubun-v01', 'raw'],
        ['pick', BY_NAME, 'gotoubun-v03', 'raw'],
        ['pick', BY_CONTENT, 'gotoubun-v01', 'raw'],
      ],
      [],
      3,
      BY_CONTENT,
      null,
    ])
  })

  it('draws a refused pick no more once its panel closes, and says it nowhere else: opened again, the panel shows none', async () => {
    vi.mocked(copies.pickCopy).mockRejectedValue(
      new Error(
        `/api/library/copies/${BY_NAME}/pick: 409 ${JSON.stringify({ error: REFUSED })}`,
      ),
    )
    const host = await admin()
    const tile = await openTile(host)
    await press(radioOf(tile, 1))
    await land()
    const drawn = refusalIn(tile)
    await act(async () => {
      tile.querySelector<HTMLButtonElement>('.panel-open')?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    const closed = tile.querySelector('.tile-panel')
    await openTile(host)
    expect([
      drawn,
      closed,
      refusalIn(tile),
      checkedIn(tile),
      noticesOf(host),
    ]).toEqual([REFUSED, null, null, 'automatic', []])
  })

  /** What a pick refused with `REFUSED` once its panel has closed says at the head of the page. */
  const PICK_SAID = `The copy shown for Go-Toubun no Hanayome v01 was not changed (${REFUSED}).`

  it('says a refusal that lands while its panel is closed once, at the head of the page: opened again, the panel shows none and the group at the stored state', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    const host = await admin()
    const tile = await openTile(host)
    await press(radioOf(tile, 1))
    await act(async () => {
      tile.querySelector<HTMLButtonElement>('.panel-open')?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    const closed = tile.querySelector('.tile-panel')
    const before = noticesOf(host)
    await act(async () => {
      picked.reject(
        new Error(
          `/api/library/copies/${BY_NAME}/pick: 409 ${JSON.stringify({ error: REFUSED })}`,
        ),
      )
      await Promise.resolve()
    })
    await land()
    const landed = noticesOf(host)
    await openTile(host)
    expect([
      closed,
      before,
      landed,
      refusalIn(tile),
      checkedIn(tile),
      noticesOf(host),
    ]).toEqual([null, [], [PICK_SAID], null, 'automatic', [PICK_SAID]])
  })

  it('draws a refusal that lands once its panel is opened again, the group at the stored state, as no notice', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    const host = await admin()
    const tile = await openTile(host)
    await press(radioOf(tile, 1))
    await act(async () => {
      tile.querySelector<HTMLButtonElement>('.panel-open')?.click()
      await Promise.resolve()
      await Promise.resolve()
    })
    const closed = tile.querySelector('.tile-panel')
    await openTile(host)
    await act(async () => {
      picked.reject(
        new Error(
          `/api/library/copies/${BY_NAME}/pick: 409 ${JSON.stringify({ error: REFUSED })}`,
        ),
      )
      await Promise.resolve()
    })
    await land()
    expect([closed, refusalIn(tile), checkedIn(tile), noticesOf(host)]).toEqual(
      [null, REFUSED, 'automatic', []],
    )
  })

  /** A press on the copies refused with `why`, as `pickCopy` and `unpickCopy` reject. */
  const refusal = (why = REFUSED) =>
    new Error(
      `/api/library/copies/${BY_NAME}/pick: 409 ${JSON.stringify({ error: why })}`,
    )
  /** Rejects a press held on `reject` with `err`, and lets what it draws land. */
  const refuse = async (reject: (err: Error) => void, err = refusal()) => {
    await act(async () => {
      reject(err)
      await Promise.resolve()
    })
    await land()
  }
  /** Every refusal drawn in a panel, by its words. */
  const inPanels = (host: HTMLElement) =>
    [...host.querySelectorAll('.match-marks > [role="alert"]')].map(
      (n) => n.textContent,
    )

  /**
   * The copies' series page as a page slot draws it, in an `Activity` shown
   * or hidden under a reader, once it has shown the page again `reveals`
   * times.
   */
  const slotAt = (mode: 'visible' | 'hidden', reveals: number) => (
    <Activity mode={mode}>
      {seriesAt(
        { panel: 'button' },
        who({ admin: true }),
        '/series/7',
        reveals,
      )}
    </Activity>
  )
  const inSlot = async () => {
    let host!: HTMLElement
    await act(async () => {
      host = mount(slotAt('visible', 0))
      await Promise.resolve()
      await Promise.resolve()
    })
    return host
  }

  it('takes a notice said before the page was hidden under a reader away once the page is shown again', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    const host = await inSlot()
    const tile = await openTile(host)
    await press(radioOf(tile, 1))
    await closeTile(tile)
    await refuse(picked.reject)
    const said = noticesOf(host)
    rerender(slotAt('hidden', 0))
    rerender(slotAt('visible', 1))
    await land()
    expect([said, noticesOf(host)]).toEqual([[PICK_SAID], []])
  })

  it.each(['open', 'closed'] as const)(
    'says a refusal that lands while the page is hidden under a reader, its panel %s, once at the head of the page shown again, and takes it away at the next reveal',
    async (panel) => {
      const picked = deferred<copies.PickAnswer>()
      vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
      const host = await inSlot()
      const tile = await openTile(host)
      await press(radioOf(tile, 1))
      if (panel === 'closed') await closeTile(tile)
      rerender(slotAt('hidden', 0))
      await refuse(picked.reject)
      rerender(slotAt('visible', 1))
      await land()
      const shown = noticesOf(host)
      const drawn = inPanels(host)
      rerender(slotAt('hidden', 1))
      rerender(slotAt('visible', 2))
      await land()
      expect([shown, drawn, noticesOf(host)]).toEqual([[PICK_SAID], [], []])
    },
  )

  /**
   * The copies' series page under a router that moves it to series 9, whose
   * one volume is another series', and back; `go` moves it. With `held`, a
   * move to series 9 waits on it, its render made and not drawn, as a move
   * whose page suspends waits.
   */
  const twoPages = async (held?: Promise<void>) => {
    vi.mocked(library.oneSeries).mockImplementation(async (id) =>
      id === 9
        ? {
            series: card({ id: 9, title: 'A Different Series' }),
            works: [
              work({ id: 4, slug: 'different-v01', title: 'Different v01' }),
            ],
          }
        : {
            series: card(),
            works: [work({ editions: [edition(), edition({ key: 'en' })] })],
          },
    )
    let navigate: ReturnType<typeof useNavigate> | undefined
    function Nav() {
      navigate = useNavigate()
      return (
        <Routes>
          <Route
            path="/series/:id"
            element={
              <Suspense>
                <Series />
                <Holds />
              </Suspense>
            }
          />
        </Routes>
      )
    }
    function Holds() {
      const { id } = useParams()
      if (held !== undefined && id === '9') use(held)
      return null
    }
    let host!: HTMLElement
    await act(async () => {
      host = mount(
        <BrowsePrefsContext.Provider
          value={{ ...browseModule.defaults, panel: 'button' }}
        >
          <GateContext.Provider
            value={{ who: who({ admin: true }), signOut: () => {} }}
          >
            <MemoryRouter initialEntries={['/series/7']}>
              <Nav />
            </MemoryRouter>
          </GateContext.Provider>
        </BrowsePrefsContext.Provider>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    const go = async (to: string) => {
      await flush(() => navigate?.(to))
      await land()
    }
    return { host, go }
  }

  it('takes a notice away on a move to another series', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    const { host, go } = await twoPages()
    const tile = await openTile(host)
    await press(radioOf(tile, 1))
    await closeTile(tile)
    await refuse(picked.reject)
    const said = noticesOf(host)
    await go('/series/9')
    expect([
      said,
      host.querySelector('h1')?.textContent,
      noticesOf(host),
    ]).toEqual([[PICK_SAID], 'A Different Series', []])
  })

  it.each(['before', 'after'] as const)(
    'closes a panel left open on a move to another series, so a refusal that lands %s the move is drawn in no panel there, back on its own series or in its panel opened again',
    async (when) => {
      const picked = deferred<copies.PickAnswer>()
      vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
      const { host, go } = await twoPages()
      const tile = await openTile(host)
      await press(radioOf(tile, 1))
      if (when === 'before') await refuse(picked.reject)
      const drawn = inPanels(host)
      await go('/series/9')
      if (when === 'after') await refuse(picked.reject)
      const there = [
        host.querySelector('h1')?.textContent,
        noticesOf(host),
        host.querySelectorAll('.tile-panel').length,
        inPanels(host),
      ]
      await go('/series/7')
      const back = host.querySelectorAll('.volumes > li')[0]
      expect([
        drawn,
        ...there,
        host.querySelector('h1')?.textContent,
        noticesOf(host),
        back.querySelector('.tile-panel') !== null,
        inPanels(host),
      ]).toEqual([
        when === 'before' ? [REFUSED] : [],
        'A Different Series',
        when === 'after' ? [PICK_SAID] : [],
        0,
        [],
        'Go-Toubun no Hanayome',
        [],
        false,
        [],
      ])
      await openTile(host)
      expect([inPanels(host), noticesOf(host)]).toEqual([[], []])
    },
  )

  it('draws a refusal that lands while a move to another series waits to be drawn in the panel still drawn, as no notice', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    const held = deferred<void>()
    const { host, go } = await twoPages(held.promise)
    const tile = await openTile(host)
    await press(radioOf(tile, 1))
    await go('/series/9')
    const waiting = host.querySelector('h1')?.textContent
    await refuse(picked.reject)
    const drawn = [inPanels(host), noticesOf(host)]
    await act(async () => {
      held.resolve()
      await Promise.resolve()
    })
    await land()
    expect([
      waiting,
      drawn,
      host.querySelector('h1')?.textContent,
      host.querySelectorAll('.tile-panel').length,
    ]).toEqual([
      'Go-Toubun no Hanayome',
      [[REFUSED], []],
      'A Different Series',
      0,
    ])
  })

  it('says each of two volumes’ refusals that land while their panels are closed, in the order they landed', async () => {
    const first = deferred<copies.PickAnswer>()
    const there = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(there.promise)
    listTwo()
    vi.mocked(library.work).mockImplementation((slug) =>
      Promise.resolve(slug === 'gotoubun-v03' ? readOf3(true) : detail()),
    )
    const host = await admin()
    const one = await openTile(host, 0)
    await press(radioOf(one, 1))
    await closeTile(one)
    const three = await openTile(host, 1)
    await press(radioOf(three, 1))
    await closeTile(three)
    await refuse(there.reject)
    await refuse(first.reject)
    expect([sentPicks(), noticesOf(host), inPanels(host)]).toEqual([
      [
        ['pick', BY_NAME, 'gotoubun-v01', 'raw'],
        ['pick', BY_NAME, 'gotoubun-v03', 'raw'],
      ],
      [
        `The copy shown for Go-Toubun no Hanayome v03 was not changed (${REFUSED}).`,
        PICK_SAID,
      ],
      [],
    ])
  })

  it('says both of one volume’s refusals that land while its panel is closed, in the order they landed', async () => {
    const LOCKED = 'database is locked'
    const first = deferred<copies.PickAnswer>()
    const again = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(again.promise)
    const host = await admin()
    const tile = await openTile(host)
    await press(radioOf(tile, 1))
    await closeTile(tile)
    await refuse(first.reject)
    await openTile(host)
    await press(radioOf(tile, 2))
    await closeTile(tile)
    await refuse(again.reject, refusal(LOCKED))
    expect([sentPicks(), noticesOf(host), inPanels(host)]).toEqual([
      [
        ['pick', BY_NAME, 'gotoubun-v01', 'raw'],
        ['pick', BY_CONTENT, 'gotoubun-v01', 'raw'],
      ],
      [
        PICK_SAID,
        `The copy shown for Go-Toubun no Hanayome v01 was not changed (${LOCKED}).`,
      ],
      [],
    ])
  })

  it('says an Automatic refused once its panel has closed in the words a pick’s are, once at the head of the page', async () => {
    const unpicked = deferred<copies.PickAnswer>()
    vi.mocked(copies.unpickCopy).mockReturnValue(unpicked.promise)
    serveDetail(pickedOf(BY_NAME))
    const host = await admin()
    const tile = await openTile(host)
    await press(automaticOf(tile).radio)
    await closeTile(tile)
    const before = noticesOf(host)
    await refuse(unpicked.reject)
    expect([sentPicks(), before, noticesOf(host), inPanels(host)]).toEqual([
      [['unpick', BY_NAME]],
      [],
      [PICK_SAID],
      [],
    ])
  })

  it('draws a refused pick no more once the page is shown again from under a reader: opened again, the panel shows none', async () => {
    vi.mocked(copies.pickCopy).mockRejectedValue(
      new Error(
        `/api/library/copies/${BY_NAME}/pick: 409 ${JSON.stringify({ error: REFUSED })}`,
      ),
    )
    const host = await admin()
    const tile = await openTile(host)
    await press(radioOf(tile, 1))
    await land()
    const drawn = refusalIn(tile)
    rerender(
      seriesAt({ panel: 'button' }, who({ admin: true }), '/series/7', 1),
    )
    await land()
    const closed = tile.querySelector('.tile-panel')
    await openTile(host)
    expect([drawn, closed, refusalIn(tile)]).toEqual([REFUSED, null, null])
  })

  it('lands focus on the chosen copy’s radio when its edition key holds a double quote and a backslash', async () => {
    const KEY = 'r"x\\y'
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    serveDetail({
      ...detail(),
      editions: [
        edition({ key: KEY, copies: rawCopies() }),
        edition({ key: 'en', label: 'English' }),
      ],
    })
    const errors: string[] = []
    const onError = (e: ErrorEvent) => {
      errors.push(String(e.error ?? e.message))
      e.preventDefault()
    }
    window.addEventListener('error', onError)
    onTestFinished(() => window.removeEventListener('error', onError))
    const host = await admin()
    const tile = await openTile(host)
    await press(radioOf(tile, 1, KEY))
    // Focus dropped to the body as the answer lands, so the landing seeks the radio.
    ;(document.activeElement as HTMLElement | null)?.blur()
    await act(async () => {
      picked.resolve({ derive: emptyDerive })
      await Promise.resolve()
    })
    await land()
    expect({
      errors,
      drawn: host.querySelector('.volumes') !== null,
      sent: sentPicks(),
      focused: (document.activeElement as HTMLElement | null)?.dataset.choice,
    }).toEqual({
      errors: [],
      drawn: true,
      sent: [['pick', BY_NAME, 'gotoubun-v01', KEY]],
      focused: `copies:${KEY}:${BY_NAME}`,
    })
  })

  it('leaves focus where the person put it in the panel when a choice’s answer lands', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    const tile = await openTile(await admin())
    radioOf(tile, 1).focus()
    await press(radioOf(tile, 1))
    const title = tile.querySelector<HTMLTextAreaElement>(
      '.metadata-editor textarea[name="title"]',
    )
    if (title === null) throw new Error('no Title field')
    title.focus()
    serveDetail(pickedOf(BY_NAME))
    picked.resolve({ derive: emptyDerive })
    await land()
    expect(checkedIn(tile)).toBe(BY_NAME)
    expect(document.activeElement).toBe(title)
  })

  /** raw's copies, with its mark, so its Split can be pressed; `without` left out. */
  const linked = (without?: string): library.WorkDetail => ({
    ...detail(),
    editions: [
      edition({
        matched: { id: 12, score: 0.97 },
        copies: rawCopies().filter((c) => c.sha256 !== without),
      }),
      edition({ key: 'en', label: 'English' }),
    ],
  })
  /** Raw's Split, asked and confirmed, its answer held by `split`. */
  const splitOut = async (tile: Element) => {
    await press(
      tile.querySelector(
        '.match-marks li > .mark > button[name="split"]',
      ) as Element,
    )
    await press(
      tile.querySelector(
        '.split-confirm button[name="confirm-split"]',
      ) as Element,
    )
  }

  it('holds a choice made while a Split is out, busy, and sends it once the Split’s answer is drawn', async () => {
    const split = deferred<matches.SplitAnswer>()
    vi.mocked(matches.splitMatch).mockReturnValue(split.promise)
    vi.mocked(copies.pickCopy).mockResolvedValue({ derive: emptyDerive })
    serveDetail(linked())
    const tile = await openTile(await admin())
    await splitOut(tile)
    await press(radioOf(tile, 1))
    expect(sentPicks()).toEqual([])
    expect(checkedIn(tile)).toBe(BY_NAME)
    expect(listOf(tile)?.getAttribute('aria-busy')).toBe('true')

    serveDetail(linked())
    split.resolve({ split: [12], derive: emptyDerive })
    await land()
    expect(sentPicks()).toEqual([['pick', BY_NAME, 'gotoubun-v01', 'raw']])
  })

  it('drops a choice held behind a Split whose answer no longer offers its copy, and does not send it when a later read offers it again', async () => {
    const split = deferred<matches.SplitAnswer>()
    vi.mocked(matches.splitMatch).mockReturnValue(split.promise)
    vi.mocked(matches.undoSplit).mockResolvedValue({ derive: emptyDerive })
    serveDetail(linked())
    const tile = await openTile(await admin())
    await splitOut(tile)
    await press(radioOf(tile, 1))
    expect(checkedIn(tile)).toBe(BY_NAME)

    // The Split's derive takes BY_NAME's copy off the volume.
    serveDetail({
      ...linked(BY_NAME),
      kept_apart: [
        { id: 12, split: 12, series: 'Other', volume: 1, slug: 'other-v01' },
      ],
    })
    split.resolve({ split: [12], derive: emptyDerive })
    await land()
    expect(sentPicks()).toEqual([])
    expect(checkedIn(tile)).toBe('automatic')
    expect(listOf(tile)?.getAttribute('aria-busy')).toBe('false')

    // Undo brings it back: the choice made before is not sent.
    serveDetail(linked())
    await press(tile.querySelector('button[name="undo-split"]') as Element)
    await land()
    expect(vi.mocked(matches.undoSplit)).toHaveBeenCalledTimes(1)
    expect(sentPicks()).toEqual([])
    expect(checkedIn(tile)).toBe('automatic')
  })

  it('drops a queued pick if the refreshed detail marks its copy as a chapter', async () => {
    const split = deferred<matches.SplitAnswer>()
    vi.mocked(matches.splitMatch).mockReturnValue(split.promise)
    vi.mocked(copies.pickCopy).mockResolvedValue({ derive: emptyDerive })
    serveDetail(linked())
    const tile = await openTile(await admin())
    await splitOut(tile)
    await press(radioOf(tile, 1))
    expect(checkedIn(tile)).toBe(BY_NAME)
    expect(sentPicks()).toEqual([])

    serveDetail(
      detail(
        rawCopies().map((c) =>
          c.sha256 === BY_NAME ? { ...c, chapter: true } : c,
        ),
      ),
    )
    split.resolve({ split: [12], derive: emptyDerive })
    await land()

    expect(sentPicks()).toEqual([])
    expect(stateOf(rowOf(tile, 1))).toBe('none')
    expect(checkedIn(tile)).toBe('automatic')
    expect(listOf(tile)?.getAttribute('aria-busy')).toBe('false')
  })

  /**
   * The switch on: the three copies are each an edition, `ja` keeping the
   * key, `ja-2` the one a pair joined; each names the digest it shows, its
   * path and its height, and `ja-2` the pair that joined it.
   */
  const apart = (keys = ['ja', 'ja-2', 'ja-3'], picked = false) => ({
    ...detail(),
    editions: [
      ...keys.map((key, i) =>
        edition({
          key,
          label: 'Raw',
          pages: [192, 190, 188][i],
          matched: key === 'ja-2' ? { id: 5, score: 0.95 } : null,
          set: {
            key: 'ja',
            chapter: false,
            sha256: [SHOWN, BY_NAME, BY_CONTENT][i],
            picked: picked && i === 0,
            path: [
              '/srv/manga/Raw/Oshinoko v01.cbz',
              '/srv/manga/Raw/Oshinoko v01b.cbz',
              '/srv/manga/Raw/Oshinoko v01c.cbz',
            ][i],
            height: [1600, 1500, null][i],
            how: key === 'ja-2' ? ('content' as const) : ('name' as const),
            pair: key === 'ja-2' ? { id: 5, score: 0.95 } : null,
          },
        }),
      ),
      edition({ key: 'en', label: 'English' }),
    ],
  })
  /** The set's group, found by its legend. */
  const setOf = (tile: Element) =>
    [...tile.querySelectorAll('fieldset.copies')].find(
      (group) =>
        group.querySelector(':scope > legend')?.textContent ===
        'Copies of ja, each an edition of its own',
    )
  /** Each row of the set's group: its path, facts, how it was found and its radio. */
  const setRows = (tile: Element) =>
    [...(setOf(tile)?.querySelectorAll('li.copy') ?? [])].map((row) => [
      row.querySelector('.copy-path')?.textContent,
      row.querySelector('.copy-facts')?.textContent,
      row.querySelector('.copy-how')?.textContent,
      stateOf(row),
    ])
  const setRadio = (tile: Element, index: number) => {
    const found = setOf(tile)
      ?.querySelectorAll('li.copy')
      [index]?.querySelector<HTMLInputElement>('input[type="radio"]')
    if (found == null) throw new Error(`no radio on copy edition ${index}`)
    return found
  }
  const setAutomatic = (tile: Element) => {
    const label = setOf(tile)?.querySelector('.copy-automatic')
    const radio = label?.querySelector<HTMLInputElement>('input[type="radio"]')
    if (label == null || radio == null) throw new Error('no Automatic')
    return { radio, words: label.textContent }
  }
  it('draws a set’s copies, each an edition of its own, as one radio group in place of the old list: Automatic first, naming the copy the plain key shows, then each copy edition’s row naming its key', async () => {
    serveDetail(apart())
    const tile = await openTile(await admin())
    expect(setOf(tile)?.tagName).toBe('FIELDSET')
    expect(setRows(tile)).toEqual([
      [
        '/srv/manga/Raw/Oshinoko v01.cbz',
        'ja · 192 pages · 1600 px',
        'Found by its name',
        'free',
      ],
      [
        '/srv/manga/Raw/Oshinoko v01b.cbz',
        'ja-2 · 190 pages · 1500 px',
        'Matched by content · 0.95',
        'free',
      ],
      [
        '/srv/manga/Raw/Oshinoko v01c.cbz',
        'ja-3 · 188 pages · height unknown',
        'Found by its name',
        'free',
      ],
    ])
    expect(
      [...(setOf(tile)?.querySelectorAll('img.copy-thumb') ?? [])].map(
        (thumb) => thumb.getAttribute('src'),
      ),
    ).toEqual(
      [SHOWN, BY_NAME, BY_CONTENT].map(
        (digest) => `/api/library/copies/${digest}/thumb`,
      ),
    )
    expect(setAutomatic(tile).radio.checked).toBe(true)
    expect(setAutomatic(tile).words).toBe('Automatic (picks Oshinoko v01)')
    expect(buttonsIn(tile)).toEqual([])
    expect(tile.querySelector('.copy-editions')).toBeNull()
    expect(tile.textContent).not.toContain('a copy of ja')
    expect(tile.querySelectorAll('fieldset.copies')).toHaveLength(1)
  })

  it('offers no pick on a chapter copy shown in its own edition', async () => {
    const answer = apart(['ja', 'ja-2'])
    serveDetail({
      ...answer,
      editions: answer.editions.map((e) =>
        e.key === 'ja-2' && e.set
          ? { ...e, set: { ...e.set, chapter: true } }
          : e,
      ),
    })

    const tile = await openTile(await admin())

    expect(setRows(tile).map((row) => row[3])).toEqual(['free', 'none'])
  })

  it('gives a copy edition the plain key at once when its radio is clicked, by picking its own copy’s digest with the work and that edition, then draws the group from the answer, the picked copy checked and focused', async () => {
    const picked = deferred<copies.PickAnswer>()
    vi.mocked(copies.pickCopy).mockReturnValue(picked.promise)
    serveDetail(apart())
    const tile = await openTile(await admin())
    const radio = setRadio(tile, 1)
    radio.focus()
    await press(radio)
    expect(sentPicks()).toEqual([['pick', BY_NAME, 'gotoubun-v01', 'ja-2']])
    expect(setOf(tile)?.getAttribute('aria-busy')).toBe('true')
    expect(buttonsIn(tile)).toEqual([])

    // The derive gives BY_NAME's copy the plain key, picked, and SHOWN's
    // `ja-2`; the plain key names SHOWN's as the automatic order's copy.
    vi.mocked(library.work).mockClear()
    vi.mocked(library.oneSeries).mockClear()
    const after = apart()
    after.editions[0].set = {
      ...(after.editions[1].set as library.CopySet),
      picked: true,
    }
    after.editions[0].pages = 190
    after.editions[0].automatic = SHOWN
    after.editions[1].set = {
      ...(apart().editions[0].set as library.CopySet),
    }
    after.editions[1].pages = 192
    serveDetail(after)
    picked.resolve({ derive: emptyDerive })
    await land()
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    expect(setRows(tile).map((row) => [row[0], row[1], row[3]])).toEqual([
      [
        '/srv/manga/Raw/Oshinoko v01b.cbz',
        'ja · 190 pages · 1500 px',
        'checked',
      ],
      ['/srv/manga/Raw/Oshinoko v01.cbz', 'ja-2 · 192 pages · 1600 px', 'free'],
      [
        '/srv/manga/Raw/Oshinoko v01c.cbz',
        'ja-3 · 188 pages · height unknown',
        'free',
      ],
    ])
    expect(setAutomatic(tile).words).toBe('Automatic (picks Oshinoko v01)')
    expect(document.activeElement).toBe(setRadio(tile, 0))
    expect(sentPicks()).toHaveLength(1)
  })

  it('hands a picked set back to the automatic pick at once when Automatic is chosen, by dropping the pick of the digest its plain key shows', async () => {
    vi.mocked(copies.unpickCopy).mockResolvedValue({ derive: emptyDerive })
    serveDetail(apart(['ja', 'ja-2', 'ja-3'], true))
    const tile = await openTile(await admin())
    expect(setRows(tile).map((row) => row[3])).toEqual([
      'checked',
      'free',
      'free',
    ])
    await press(setAutomatic(tile).radio)
    await land()
    expect(sentPicks()).toEqual([['unpick', SHOWN]])
    expect(buttonsIn(tile)).toEqual([])
  })

  it.each([
    [
      ['ja', 'ja-2', 'ja-3'],
      'Split ja-2, ja and ja-3',
      'Split ja-2 off this volume? ja and ja-3 go with it, as copies of the same volume: their files go back to where their names put them, unless they match another book or volume.',
    ],
    [
      ['ja', 'ja-2'],
      'Split ja-2 and ja',
      'Split ja-2 off this volume? ja goes with it, as a copy of the same volume: their files go back to where their names put them, unless they match another book or volume.',
    ],
  ])(
    'asks before a Split of a copy edition, naming every edition of its set that goes with it (%j)',
    async (keys, confirm, words) => {
      vi.mocked(matches.splitMatch).mockResolvedValue({
        split: [5],
        derive: emptyDerive,
      })
      serveDetail(apart(keys))
      const tile = await openTile(await admin())
      const splits = [
        ...tile.querySelectorAll<HTMLButtonElement>(
          '.match-marks button[name="split"]',
        ),
      ]
      expect(splits.map((b) => b.dataset.pair)).toEqual(['5'])
      await press(splits[0])
      const question = tile.querySelector('.split-confirm')
      expect(question?.getAttribute('aria-label')).toBe(
        `${confirm} off this volume`,
      )
      expect(question?.querySelector('p')?.textContent).toBe(words)
      expect(
        [...(question?.querySelectorAll('button') ?? [])].map(
          (b) => b.textContent,
        ),
      ).toEqual([confirm, 'Cancel'])
      await press(
        question?.querySelector('button[name="confirm-split"]') as Element,
      )
      await land()
      expect(vi.mocked(matches.splitMatch).mock.calls).toEqual([
        [5, 'gotoubun-v01', 'ja-2'],
      ])
    },
  )

  it('shows a reader no copy edition’s group and no choice, though the volume’s read carried the sets', async () => {
    serveDetail(apart())
    const tile = await openTile(
      await settleWith({ panel: 'button' }, who({ admin: false })),
    )
    expect(vi.mocked(library.work).mock.calls).toEqual([['gotoubun-v01']])
    expect(tile.querySelector('.copies')).toBeNull()
    expect(tile.querySelector('.tile-panel input[type="radio"]')).toBeNull()
  })
})

/**
 * **A read for a series the reader has left, answering late.**
 *
 * A link from one series to another reuses this instance rather than
 * remounting it, the same thing the edition-selector test above drives, so
 * the departed series' read can still be out, and the server need not answer
 * in order. The store keeps each answer under its own series' address, and
 * the page draws only the address it names now, so the departed series'
 * answer or failure, landing late, is never drawn under the heading of the
 * one the reader asked for.
 *
 * `deferred` rather than two `mockResolvedValueOnce`s: mocked promises resolve
 * in call order, so no answer would land after its series was left.
 */
describe('Series, a load for a series the reader has already left', () => {
  const twoSeries = async (
    first: Promise<{ series: library.SeriesDetail; works: library.WorkCard[] }>,
  ) => {
    const second = deferred<{
      series: library.SeriesDetail
      works: library.WorkCard[]
    }>()
    vi.mocked(library.oneSeries)
      .mockReturnValueOnce(first)
      .mockReturnValueOnce(second.promise)

    let navigate: ReturnType<typeof useNavigate> | undefined
    function Nav() {
      navigate = useNavigate()
      return (
        <Routes>
          <Route path="/series/:id" element={<Series />} />
        </Routes>
      )
    }
    let host!: HTMLElement
    await act(async () => {
      host = mount(
        <BrowsePrefsContext.Provider value={browseModule.defaults}>
          <MemoryRouter initialEntries={['/series/7']}>
            <Nav />
          </MemoryRouter>
        </BrowsePrefsContext.Provider>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    await flush(() => navigate?.('/series/9'))
    await flush(() =>
      second.resolve({
        series: card({ id: 9, title: 'A Different Series' }),
        works: [work({ id: 4, slug: 'different-v01' })],
      }),
    )
    expect(host.querySelector('h1')?.textContent).toBe('A Different Series')
    return host
  }

  it('is not drawn when it answers after the reader has moved on', async () => {
    const first = deferred<{
      series: library.SeriesDetail
      works: library.WorkCard[]
    }>()
    const host = await twoSeries(first.promise)
    await flush(() => first.resolve({ series: card(), works: [work()] }))
    expect(host.querySelector('h1')?.textContent).toBe('A Different Series')
  })

  it('does not put its failure over the series that loaded', async () => {
    const first = deferred<{
      series: library.SeriesDetail
      works: library.WorkCard[]
    }>()
    const host = await twoSeries(first.promise)
    await flush(() => first.reject(new Error('/api/library/series/7: 500')))
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('A Different Series')
  })
})

/**
 * **The series is read through the store** (spec
 * `2026-10-28-loading-library-design.md` §6.3): a return draws what was kept
 * and reads it again, and a move to a series not kept draws nothing of the one
 * left while the next loads.
 */
describe('Series, read through the store', () => {
  const seven: SeriesPage = {
    series: card(),
    works: [
      work(),
      work({
        id: 2,
        slug: 'gotoubun-v03',
        title: 'Go-Toubun no Hanayome v03',
        volume: 3,
      }),
    ],
  }
  const nine: SeriesPage = {
    series: card({ id: 9, title: 'A Different Series' }),
    works: [
      work({
        id: 4,
        slug: 'different-v01',
        title: 'A Different Series v01',
      }),
    ],
  }

  /**
   * Each heading by its words and class, the wait line by its words, and
   * each volume tile by its title and its cover's `src`, `null` where it
   * draws none.
   */
  const drawn = (host: HTMLElement) =>
    JSON.stringify({
      headings: [...host.querySelectorAll('h1')].map((h) => [
        h.textContent,
        h.className,
      ]),
      waiting: [...host.querySelectorAll('[role="status"]')].map(
        (line) => line.textContent,
      ),
      volumes: [...host.querySelectorAll('.volumes li')].map((li) => [
        li.querySelector('.title')?.textContent,
        li.querySelector('img')?.getAttribute('src') ?? null,
      ]),
    })

  const sevenDrawn = JSON.stringify({
    headings: [['Go-Toubun no Hanayome', '']],
    waiting: [],
    volumes: [
      [
        'Go-Toubun no Hanayome v01',
        '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
      ],
      [
        'Go-Toubun no Hanayome v03',
        '/api/works/gotoubun-v03/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
      ],
    ],
  })
  const nineDrawn = JSON.stringify({
    headings: [['A Different Series', '']],
    waiting: [],
    volumes: [
      [
        'A Different Series v01',
        '/api/works/different-v01/raw/pages/0/thumb?v=c0ffee-0-1&w=256',
      ],
    ],
  })
  const nothing = JSON.stringify({
    headings: [['Series', 'visually-hidden']],
    waiting: [],
    volumes: [],
  })
  const waiting = JSON.stringify({
    headings: [['Series', 'visually-hidden']],
    waiting: ['Loading…'],
    volumes: [],
  })

  let navigate: ReturnType<typeof useNavigate> | undefined
  function Nav() {
    navigate = useNavigate()
    return (
      <Routes>
        <Route path="/series/:id" element={<Series />} />
      </Routes>
    )
  }
  /** A series page at `path`, with `after` drawn after it. */
  const screenAt = (path: string, after?: React.ReactNode) => (
    <BrowsePrefsContext.Provider value={browseModule.defaults}>
      <MemoryRouter initialEntries={[path]}>
        <Nav />
        {after}
      </MemoryRouter>
    </BrowsePrefsContext.Provider>
  )

  beforeEach(() => {
    vi.clearAllMocks()
  })

  it('draws the kept series in its first render on a remount, each tile with the cover it had, and reads it again once', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue(seven)
    let host!: HTMLElement
    await act(async () => {
      host = mount(screenAt('/series/7'))
    })
    await flush()
    await flush()
    expect(drawn(host)).toBe(sevenDrawn)

    rerender(<div />)
    vi.mocked(library.oneSeries).mockClear()
    vi.mocked(library.oneSeries).mockReturnValueOnce(
      deferred<SeriesPage>().promise,
    )
    const first: { drawn?: string } = {}
    rerender(
      screenAt(
        '/series/7',
        <FirstCommit read={() => drawn(host)} into={first} />,
      ),
    )
    expect(first.drawn).toBe(sevenDrawn)
    expect(drawn(host)).toBe(sevenDrawn)
    await flush()
    await flush()
    expect(drawn(host)).toBe(sevenDrawn)
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
  })

  it('draws nothing of a kept series marked stale before a return, and draws its re-read once it lands', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue(seven)
    let host!: HTMLElement
    await act(async () => {
      host = mount(screenAt('/series/7'))
    })
    await flush()
    await flush()
    expect(drawn(host)).toBe(sevenDrawn)

    rerender(<div />)
    invalidateLibraryViews()
    vi.mocked(library.oneSeries).mockClear()
    const again = deferred<SeriesPage>()
    vi.mocked(library.oneSeries).mockReturnValueOnce(again.promise)
    rerender(screenAt('/series/7'))
    expect(drawn(host)).toBe(nothing)
    await flush(() => again.resolve(seven))
    await flush()
    expect(drawn(host)).toBe(sevenDrawn)
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
  })

  it('draws nothing of the series left on a move to one not kept, Loading… from 200 ms, and the next series in one step once it lands', async () => {
    holdTheClock()
    const next = deferred<SeriesPage>()
    vi.mocked(library.oneSeries).mockImplementation((id) =>
      id === 7 ? Promise.resolve(seven) : next.promise,
    )
    let host!: HTMLElement
    await act(async () => {
      host = mount(screenAt('/series/7'))
    })
    await flush()
    await flush()
    expect(drawn(host)).toBe(sevenDrawn)

    await flush(() => {
      void navigate?.('/series/9')
    })
    expect(drawn(host)).toBe(nothing)
    pass(WAIT_DRAWN_AFTER_MS - 1)
    expect(drawn(host)).toBe(nothing)
    pass(1)
    expect(drawn(host)).toBe(waiting)
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([
      [7, undefined],
      [9, undefined],
    ])

    const seen = watchDrawn(() => drawn(host))
    await flush(() => next.resolve(nine))
    await flush()
    seen.stop()
    expect([...seen.seen]).toEqual([waiting, nineDrawn])
  })
})

describe('Series, its View panel — spec §2', () => {
  beforeEach(() => {
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [work()],
    })
  })

  /**
   * Each row of the open panel: its words, its kind and its choices. Read
   * through `control`, as the slider's label names its range by `for`.
   */
  const rows = (panel: HTMLElement) =>
    [...panel.querySelectorAll('label')].map((label) => {
      const control = label.control
      return [
        (label.querySelector('span') ?? label).textContent,
        control instanceof HTMLInputElement ? control.type : control?.tagName,
        [...label.querySelectorAll('option')].map((o) => o.textContent),
      ]
    })

  it('holds Layout, Edition selector, Panel, Cover size, Show full grid titles, Always show aligned and Reset, in sentence case', async () => {
    let host!: HTMLElement
    await act(async () => {
      host = mount(
        <BrowseControlsContext.Provider
          value={{ change: () => {}, reset: () => {} }}
        >
          <MemoryRouter initialEntries={['/series/7']}>
            <Routes>
              <Route path="/series/:id" element={<Series />} />
            </Routes>
          </MemoryRouter>
        </BrowseControlsContext.Provider>,
      )
    })
    await flush()
    const button = host.querySelector<HTMLButtonElement>(
      '.page-head .view-button',
    )
    if (!button) throw new Error('no View button beside the title')
    act(() => {
      button.click()
    })
    const panel = document.getElementById(
      button.getAttribute('aria-controls') ?? '',
    )
    if (!panel || panel.hidden) throw new Error('View opened nothing')
    expect(rows(panel)).toEqual([
      ['Layout', 'SELECT', ['Grid', 'Table']],
      ['Edition selector', 'checkbox', []],
      ['Panel', 'SELECT', ['Off', 'Button', 'On-select']],
      ['Cover size', 'range', []],
      ['Show full grid titles', 'checkbox', []],
      ['Always show aligned', 'checkbox', []],
    ])
    expect(
      [...panel.querySelectorAll('button')].map((b) => b.textContent),
    ).toEqual(['Reset'])
  })

  // `library.css` keeps every ⇄ shown under this attribute; the browser
  // project measures that, and CI runs only this project.
  it('marks the volumes to keep ⇄ shown while Always show aligned is on, and only then', async () => {
    const on = await settleWith({ alwaysShowAligned: true })
    const off = await settleWith({ alwaysShowAligned: false })
    expect(
      [on, off].map((host) =>
        host.querySelector('ul.volumes')?.getAttribute('data-aligned'),
      ),
    ).toEqual(['always', null])
  })
})

/**
 * The open panel is laid at once and again from one `ResizeObserver` on its
 * tile, and on nothing else (O283). jsdom has no observer, so a stub stands
 * in: it keeps what each one watches and whether it is still connected, and
 * a case reports a resize through it.
 */
describe('Series, the open panel’s observer (O283)', () => {
  class StubResizeObserver {
    static made: StubResizeObserver[] = []
    watched: Element[] = []
    connected = true
    report: () => void
    constructor(report: () => void) {
      this.report = report
      StubResizeObserver.made.push(this)
    }
    observe(el: Element) {
      this.watched.push(el)
    }
    unobserve(el: Element) {
      this.watched = this.watched.filter((each) => each !== el)
    }
    disconnect() {
      this.connected = false
      this.watched = []
    }
  }

  /** What each observer still connected watches. */
  const watching = () =>
    StubResizeObserver.made
      .filter((each) => each.connected)
      .map((each) => each.watched)

  beforeEach(() => {
    vi.clearAllMocks()
    StubResizeObserver.made = []
    vi.stubGlobal('ResizeObserver', StubResizeObserver)
    vi.mocked(library.work).mockResolvedValue({
      ...work(),
      alignments: [],
      series: null,
    })
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [
        work(),
        work({
          id: 2,
          slug: 'gotoubun-v03',
          title: 'Go-Toubun no Hanayome v03',
          volume: 3,
        }),
      ],
    })
  })
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('watches the open tile and its grid, with one observer, until its panel closes or another opens', async () => {
    // A reader, so the panel holds no editor and its Title field's own
    // observer.
    const host = await settleWith({ panel: 'button' }, who())
    const grid = host.querySelector('.volumes')
    const tiles = [...host.querySelectorAll('.volumes > li')]
    expect(watching(), 'nothing open').toEqual([])

    await openTile(host, 0)
    expect(watching(), 'the first open').toEqual([[tiles[0], grid]])

    await openTile(host, 1)
    expect(watching(), 'the second open').toEqual([[tiles[1], grid]])

    await act(async () => {
      tiles[1].querySelector<HTMLButtonElement>('.panel-open')?.click()
      await Promise.resolve()
    })
    expect(tiles[1].querySelector('.tile-panel'), 'closed').toBeNull()
    expect(watching(), 'none open').toEqual([])
  })

  it('lays the panel from its tile as it opens, and again at each report', async () => {
    const host = await settleWith({ panel: 'button' }, who())
    const tile = await openTile(host, 0)
    const panel = tile.querySelector('.tile-panel')
    expect(vi.mocked(tilePanel.layPanel).mock.calls).toEqual([[panel, tile]])

    const [observer] = StubResizeObserver.made
    observer.report()
    expect(vi.mocked(tilePanel.layPanel).mock.calls).toEqual([
      [panel, tile],
      [panel, tile],
    ])
  })

  it('watches and lays the panel drawn again when the layout goes to the table and back with it open', async () => {
    // In `on-select` mode focus outside a tile keeps the panel, so a
    // keyboard can reach View and change the layout with one open.
    const drawnAs = (layout: 'grid' | 'table') => (
      <BrowsePrefsContext.Provider
        value={{ ...browseModule.defaults, panel: 'on-select', layout }}
      >
        <GateContext.Provider value={{ who: who(), signOut: () => {} }}>
          <MemoryRouter initialEntries={['/series/7']}>
            <Routes>
              <Route path="/series/:id" element={<Series />} />
            </Routes>
          </MemoryRouter>
        </GateContext.Provider>
      </BrowsePrefsContext.Provider>
    )
    let host!: HTMLElement
    await act(async () => {
      host = mount(drawnAs('grid'))
      await Promise.resolve()
      await Promise.resolve()
    })
    const first = host.querySelector('.volumes > li')
    await act(async () => {
      first
        ?.querySelector<HTMLElement>(':scope > .tile-body > a:not(.get)')
        ?.focus()
      await Promise.resolve()
    })
    expect(
      first?.querySelector('.tile-panel'),
      'opened by focus',
    ).not.toBeNull()

    rerender(drawnAs('table'))
    expect(watching(), 'the table').toEqual([])

    rerender(drawnAs('grid'))
    const grid = host.querySelector('.volumes')
    const tile = host.querySelector('.volumes > li')
    const panel = tile?.querySelector('.tile-panel')
    expect(tile, 'a tile drawn anew').not.toBe(first)
    expect(panel, 'the panel drawn in it').not.toBeNull()
    const [watched, ...more] = watching()
    expect(more, 'one observer').toEqual([])
    expect(watched?.[0], 'its tile').toBe(tile)
    expect(watched?.[1], 'its grid').toBe(grid)
    const laid = vi.mocked(tilePanel.layPanel).mock.calls.at(-1)
    expect(laid?.[0], 'laid').toBe(panel)
    expect(laid?.[1], 'from its tile').toBe(tile)
  })
})

/**
 * The panel's closes (O283): Escape, a press outside, `i` again, and in
 * `button` mode focus arriving outside; each waits for the Title field's
 * save, so none loses a typed title. jsdom has no pointer, so a press is
 * dispatched where it would land, as `Sidebar.test.tsx` does;
 * `Series.panel.browser.test.tsx` presses with a real mouse.
 */
describe('Series, closing a volume’s panel (O283)', () => {
  const renamed = 'Go-Toubun no Hanayome, volume 1'
  const third = work({
    id: 2,
    slug: 'gotoubun-v03',
    title: 'Go-Toubun no Hanayome v03',
    volume: 3,
  })
  const stored = (title: string): metadata.PatchResult => ({
    taiyaku_library: 1,
    updated: '2026-11-14T00:00:00Z',
    title,
    persisted: true,
  })

  beforeEach(() => {
    vi.clearAllMocks()
    // Reset, not only cleared: a once-answer a case left unused would
    // otherwise answer the next case's first call.
    vi.mocked(metadata.patchWork).mockReset()
    vi.mocked(library.oneSeries).mockReset()
    vi.mocked(library.work).mockResolvedValue({
      ...work(),
      alignments: [],
      series: null,
    })
  })

  /**
   * The page in `panel` mode for an administrator who may download, in
   * `.library > main` as the shell draws it, with View's controls, so
   * `.view-button` is drawn beside the title.
   */
  async function page(
    panel: 'button' | 'on-select',
    works = [work(), third],
  ): Promise<HTMLElement> {
    vi.mocked(library.oneSeries).mockResolvedValue({ series: card(), works })
    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(
        <BrowsePrefsContext.Provider
          value={{ ...browseModule.defaults, panel }}
        >
          <BrowseControlsContext.Provider
            value={{ change: () => {}, reset: () => {} }}
          >
            <GateContext.Provider
              value={{ who: who({ admin: true }), signOut: () => {} }}
            >
              <div className="library">
                <main>
                  <MemoryRouter initialEntries={['/series/7']}>
                    <Routes>
                      <Route path="/series/:id" element={<Series />} />
                    </Routes>
                  </MemoryRouter>
                </main>
              </div>
            </GateContext.Provider>
          </BrowseControlsContext.Provider>
        </BrowsePrefsContext.Provider>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    if (!host) throw new Error('nothing mounted')
    expect(tilesOf(host)).toHaveLength(works.length)
    return host
  }

  const tilesOf = (host: HTMLElement) => [
    ...host.querySelectorAll<HTMLElement>('.volumes > li'),
  ]
  const need = <T extends Element>(el: T | null | undefined, what: string) => {
    if (!el) throw new Error(`no ${what}`)
    return el
  }
  const panelIn = (tile: Element) => tile.querySelector('.tile-panel')
  const iOf = (tile: Element) =>
    need(
      tile.querySelector<HTMLButtonElement>(
        ':scope > .tile-body > .panel-open',
      ),
      'i',
    )
  const linkOf = (tile: Element) =>
    need(
      tile.querySelector<HTMLAnchorElement>(
        ':scope > .tile-body > a:not(.get)',
      ),
      'link',
    )
  const fieldOf = (tile: Element) =>
    need(
      tile.querySelector<HTMLTextAreaElement>(
        ".tile-panel textarea[name='title']",
      ),
      'Title field',
    )
  const downloadIn = (tile: Element) =>
    need(tile.querySelector<HTMLAnchorElement>('.tile-panel a.get'), '↓')
  const headingOf = (host: HTMLElement) =>
    need(host.querySelector<HTMLElement>('h1'), 'heading')
  const viewOf = (host: HTMLElement) =>
    need(host.querySelector<HTMLButtonElement>('.view-button'), 'View')
  const calls = () => vi.mocked(metadata.patchWork).mock.calls

  const focusOn = (el: HTMLElement) =>
    flush(() => {
      el.focus()
    })
  /** A key pressed where focus is, as a keyboard sends it. */
  const key = (init: KeyboardEventInit) =>
    flush(() => {
      ;(document.activeElement ?? document.body).dispatchEvent(
        new KeyboardEvent('keydown', {
          bubbles: true,
          cancelable: true,
          ...init,
        }),
      )
    })
  const pressEscape = (init: KeyboardEventInit = {}) =>
    key({ key: 'Escape', ...init })
  const pressOn = (target: Element, at: MouseEventInit = {}) =>
    flush(() => {
      target.dispatchEvent(
        new MouseEvent('pointerdown', { bubbles: true, ...at }),
      )
    })
  /** React's `onMouseEnter` listens for `mouseover`. */
  const hoverOn = (target: Element) =>
    flush(() => {
      target.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }))
    })

  /** The first tile's panel open in `button` mode, a title typed in it. */
  async function typedIn(title = renamed) {
    const host = await page('button')
    const tile = await openTile(host, 0)
    const field = fieldOf(tile)
    await focusOn(field)
    await typeInto(field, title)
    return { host, tile, field }
  }

  it('closes on Escape and sends focus back to i', async () => {
    const host = await page('button')
    const tile = await openTile(host, 0)
    await focusOn(downloadIn(tile))
    await pressEscape()
    expect(host.querySelector('.tile-panel')).toBeNull()
    expect(document.activeElement).toBe(iOf(tile))
  })

  it('puts the title back on an Escape in the Title field, and closes on the next', async () => {
    const { tile, field } = await typedIn()
    await pressEscape()
    expect({
      open: panelIn(tile) !== null,
      value: field.value,
      focused: document.activeElement === field,
    }).toEqual({
      open: true,
      value: 'Go-Toubun no Hanayome v01',
      focused: true,
    })

    await pressEscape()
    expect(panelIn(tile)).toBeNull()
    expect(document.activeElement).toBe(iOf(tile))
    expect(calls()).toEqual([])
  })

  it('stops the Escape that closes it on the way down', async () => {
    const host = await page('button')
    const heard: string[] = []
    const hear = (event: KeyboardEvent) => {
      heard.push(event.key)
    }
    document.addEventListener('keydown', hear)
    onTestFinished(() => {
      document.removeEventListener('keydown', hear)
    })
    const tile = await openTile(host, 0)
    await focusOn(downloadIn(tile))
    await pressEscape()
    expect(panelIn(tile)).toBeNull()
    expect(heard, 'the Escape that closed it').toEqual([])

    // With no panel open, the same Escape reaches the document.
    await pressEscape()
    expect(heard, 'an Escape with none open').toEqual(['Escape'])
  })

  it.each([
    ['isComposing', { isComposing: true }],
    ['keyCode 229', { keyCode: 229 }],
  ] as const)(
    'leaves an Escape that ends a composition alone (%s)',
    async (_, init) => {
      const host = await page('button')
      const tile = await openTile(host, 0)
      await focusOn(downloadIn(tile))
      await pressEscape(init)
      expect(panelIn(tile)).not.toBeNull()
    },
  )

  it('closes on a press outside its tile and panel, and not on one inside', async () => {
    const host = await page('button')
    const tile = await openTile(host, 0)
    for (const inside of [
      fieldOf(tile),
      need(tile.querySelector('.alignment-panel'), 'alignment detail'),
      iOf(tile),
      linkOf(tile),
    ]) {
      await pressOn(inside)
    }
    expect(panelIn(tile), 'after presses inside').not.toBeNull()
    await pressOn(headingOf(host))
    expect(panelIn(tile), 'after a press outside').toBeNull()
  })

  it('closes when focus arrives outside it in button mode, and not in on-select', async () => {
    const button = await page('button')
    const tile = await openTile(button, 0)
    await focusOn(fieldOf(tile))
    expect(panelIn(tile), 'focus inside').not.toBeNull()
    await focusOn(viewOf(button))
    expect(panelIn(tile), 'button mode').toBeNull()

    const onSelect = await page('on-select')
    const [first] = tilesOf(onSelect)
    await hoverOn(linkOf(first))
    expect(panelIn(first), 'opened by the pointer').not.toBeNull()
    await focusOn(viewOf(onSelect))
    expect(panelIn(first), 'on-select mode').not.toBeNull()
  })

  it('closes on focus arriving outside once the mode an open on-select panel is in changes to button', async () => {
    // In `on-select` mode focus outside a tile keeps the panel, so a
    // keyboard can reach View and change the mode with one open.
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [work(), third],
    })
    const screenIn = (panel: 'button' | 'on-select') => (
      <BrowsePrefsContext.Provider value={{ ...browseModule.defaults, panel }}>
        <GateContext.Provider value={{ who: who(), signOut: () => {} }}>
          <MemoryRouter initialEntries={['/series/7']}>
            <Routes>
              <Route path="/series/:id" element={<Series />} />
            </Routes>
          </MemoryRouter>
        </GateContext.Provider>
      </BrowsePrefsContext.Provider>
    )
    let host!: HTMLElement
    await act(async () => {
      host = mount(screenIn('on-select'))
      await Promise.resolve()
      await Promise.resolve()
    })
    const [first, second] = tilesOf(host)
    await hoverOn(linkOf(first))
    await focusOn(need(host.querySelector<HTMLElement>('.page-back'), 'Back'))
    expect(panelIn(first), 'on-select mode').not.toBeNull()

    rerender(screenIn('button'))
    expect(panelIn(first), 'the mode changed').not.toBeNull()
    await focusOn(linkOf(second))
    expect(panelIn(first), 'button mode').toBeNull()
  })

  it('closes an on-select panel on Escape with focus back on the tile’s link, and leaves it closed', async () => {
    const host = await page('on-select')
    const [tile] = tilesOf(host)
    await hoverOn(linkOf(tile))
    await focusOn(fieldOf(tile))
    // The field's own Escape: the panel stays.
    await pressEscape()
    expect(panelIn(tile)?.contains(document.activeElement)).toBe(true)

    await pressEscape()
    expect(document.activeElement).toBe(linkOf(tile))
    await flush()
    expect(host.querySelector('.tile-panel')).toBeNull()
  })

  it('closes an unreadable tile’s on-select panel on Escape with focus still in the page', async () => {
    const lost = work({ editions: [edition({ missing: 2 })] })
    const host = await page('on-select', [lost, third])
    const [tile] = tilesOf(host)
    const box = need(
      tile.querySelector<HTMLElement>(':scope > .tile-body > .tile-unreadable'),
      'unreadable box',
    )
    await hoverOn(box)
    // The fixture tells: the panel is open, and the tile has no link and
    // no ↓ to send focus to.
    expect(panelIn(tile)).not.toBeNull()
    expect(tile.querySelector('a')).toBeNull()

    await pressEscape()
    expect(document.activeElement).toBe(box)
    await flush()
    expect(host.querySelector('.tile-panel')).toBeNull()
  })

  it('closes an unreadable tile’s on-select panel on Escape with focus on its corner ↓, where it has one', async () => {
    // Opens the broken raw edition, and shows the whole English one.
    const lost = work({
      editions: [
        edition({ key: 'en', label: 'English' }),
        edition({ missing: 2 }),
      ],
      opens: 'raw',
    })
    const host = await page('on-select', [lost, third])
    const [tile] = tilesOf(host)
    await hoverOn(
      need(
        tile.querySelector(':scope > .tile-body > .tile-unreadable'),
        'unreadable box',
      ),
    )
    const get = need(
      tile.querySelector<HTMLElement>(':scope > .tile-body > a.get'),
      '↓',
    )
    // The fixture tells: the panel is open, and the tile has no link.
    expect(panelIn(tile)).not.toBeNull()
    expect(tile.querySelector(':scope > .tile-body > a:not(.get)')).toBeNull()

    await pressEscape()
    expect(document.activeElement).toBe(get)
    await flush()
    expect(host.querySelector('.tile-panel')).toBeNull()
  })

  it('keeps an on-select panel when the pointer leaves its tile', async () => {
    const host = await page('on-select')
    const [tile] = tilesOf(host)
    const link = linkOf(tile)
    await hoverOn(link)
    expect(panelIn(tile), 'opened by the pointer').not.toBeNull()
    await flush(() => {
      link.dispatchEvent(
        new MouseEvent('mouseout', {
          bubbles: true,
          relatedTarget: headingOf(host),
        }),
      )
    })
    expect(panelIn(tile)).not.toBeNull()
  })

  it.each([
    [
      'Escape after focus moves to ↓ Download',
      async (_: HTMLElement, tile: Element) => {
        await focusOn(downloadIn(tile))
        await pressEscape()
      },
      'closed',
    ],
    [
      'a press outside with focus still in the field',
      async (host: HTMLElement) => {
        await pressOn(headingOf(host))
      },
      'closed',
    ],
    [
      'a click on i',
      async (_: HTMLElement, tile: Element) => {
        await press(iOf(tile))
      },
      'closed',
    ],
    [
      'focus arriving on .view-button',
      async (host: HTMLElement) => {
        await focusOn(viewOf(host))
      },
      'closed',
    ],
    [
      'a click on the second tile’s i',
      async (host: HTMLElement) => {
        await press(iOf(tilesOf(host)[1]))
      },
      'second open',
    ],
  ] as const)(
    'saves a changed title before the panel closes, on %s',
    async (_, close, end) => {
      const save = deferred<metadata.PatchResult>()
      vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
      const { host, tile } = await typedIn()
      await close(host, tile)
      const sent = [['gotoubun-v01', { title: renamed }]]
      expect({ drawn: panelIn(tile) !== null, calls: calls() }).toEqual({
        drawn: true,
        calls: sent,
      })

      await flush(() => {
        save.resolve(stored(renamed))
      })
      await flush()
      const [first, second] = tilesOf(host)
      expect({
        first: panelIn(first) !== null,
        second: panelIn(second) !== null,
        calls: calls(),
      }).toEqual({
        first: false,
        second: end === 'second open',
        calls: sent,
      })
    },
  )

  it('keeps the panel open, its failure under the field, when the save a close needs fails', async () => {
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const { host, tile } = await typedIn()
    await pressOn(headingOf(host))
    await flush(() => {
      save.reject(new Error('/api/library/works/gotoubun-v01: 500'))
    })
    await flush()
    expect(panelIn(tile)).not.toBeNull()
    expect(tile.querySelector('.tile-panel p.failure')?.textContent).toBe(
      '/api/library/works/gotoubun-v01: 500',
    )
  })

  it('moves an on-select panel only once the save out has landed', async () => {
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const host = await page('on-select')
    const [first, second] = tilesOf(host)
    await hoverOn(linkOf(first))
    const field = fieldOf(first)
    await focusOn(field)
    await typeInto(field, renamed)
    await flush(() => {
      field.blur()
    })
    expect(calls()).toEqual([['gotoubun-v01', { title: renamed }]])

    await hoverOn(linkOf(second))
    expect({
      first: panelIn(first) !== null,
      second: panelIn(second) !== null,
    }).toEqual({ first: true, second: false })

    await flush(() => {
      save.resolve(stored(renamed))
    })
    await flush()
    expect({
      first: panelIn(first) !== null,
      second: panelIn(second) !== null,
      calls: calls().length,
    }).toEqual({ first: false, second: true, calls: 1 })
  })

  it('stays on the open on-select panel’s tile when the pointer comes back to it while a move waits on the save out', async () => {
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const host = await page('on-select')
    const [first, second] = tilesOf(host)
    await hoverOn(linkOf(first))
    const field = fieldOf(first)
    await focusOn(field)
    await typeInto(field, renamed)
    await flush(() => {
      field.blur()
    })
    await hoverOn(linkOf(second))
    expect({
      first: panelIn(first) !== null,
      second: panelIn(second) !== null,
    }).toEqual({ first: true, second: false })

    // The newer choice replaces the move waiting on the save.
    await hoverOn(linkOf(first))
    await flush(() => {
      save.resolve(stored(renamed))
    })
    await flush()
    expect({
      first: panelIn(first) !== null,
      second: panelIn(second) !== null,
      calls: calls().length,
    }).toEqual({ first: true, second: false, calls: 1 })
  })

  it('sends nothing when the pointer or focus comes back to the open on-select panel’s tile', async () => {
    vi.mocked(metadata.patchWork).mockRejectedValueOnce(
      new Error('/api/library/works/gotoubun-v01: 500'),
    )
    const host = await page('on-select')
    const [tile] = tilesOf(host)
    const link = linkOf(tile)
    await hoverOn(link)
    const field = fieldOf(tile)
    await focusOn(field)
    await typeInto(field, renamed)
    await flush(() => {
      field.blur()
    })
    // The fixture tells: the save failed, and the field holds the title
    // it did not store.
    expect({
      calls: calls().length,
      failure: tile.querySelector('.tile-panel p.failure')?.textContent,
      value: field.value,
    }).toEqual({
      calls: 1,
      failure: '/api/library/works/gotoubun-v01: 500',
      value: renamed,
    })

    await hoverOn(link)
    await focusOn(link)
    await focusOn(field)
    expect({ open: panelIn(tile) !== null, calls: calls().length }).toEqual({
      open: true,
      calls: 1,
    })
  })

  /**
   * jsdom lays nothing out, so the boxes are given: the page area 1216 by
   * 900 px at 224 px from the left of a window 1440 by 900, the document
   * scrolled 300 px down, and a 15 px scrollbar down the right of each and
   * across its foot, each scrolling down and across as `scrolls` says:
   * a strip it does not scroll by is still there, as `scrollbar-gutter:
   * stable` keeps it. Answers what the page's heading and its two
   * scrollers are.
   */
  function laidOut(
    host: HTMLElement,
    scrolls: { down: boolean; across: boolean } = { down: true, across: true },
  ) {
    const main = need(
      host.querySelector<HTMLElement>('.library > main'),
      'page area',
    )
    const root = document.documentElement
    vi.spyOn(main, 'getBoundingClientRect').mockReturnValue({
      left: 224,
      top: 0,
      width: 1216,
      height: 900,
    } as DOMRect)
    const scrolled = vi.spyOn(root, 'getBoundingClientRect').mockReturnValue({
      left: 0,
      top: -300,
      width: 1425,
      height: 2000,
    } as DOMRect)
    for (const [el, width, height] of [
      [main, 1201, 885],
      [root, 1425, 885],
    ] as const) {
      for (const [name, value] of [
        ['clientWidth', width],
        ['clientHeight', height],
        ['scrollWidth', scrolls.across ? width + 400 : width],
        ['scrollHeight', scrolls.down ? height + 2000 : height],
      ] as const) {
        Object.defineProperty(el, name, { value, configurable: true })
      }
    }
    onTestFinished(() => {
      scrolled.mockRestore()
      for (const name of [
        'clientWidth',
        'clientHeight',
        'scrollWidth',
        'scrollHeight',
      ]) {
        Reflect.deleteProperty(root, name)
      }
    })
    return { main, root, heading: headingOf(host) }
  }

  // A press on a scroller's scrollbar reaches the page as a press on the
  // scroller, and keeps the panel, so ↓ Download can be scrolled to.
  it.each([
    ['main’s scrollbar, down its right', 'main', 1432, 450],
    ['main’s scrollbar, across its foot', 'main', 800, 893],
    ['the root’s scrollbar, down its right', 'root', 1432, 450],
    ['the root’s scrollbar, across its foot', 'root', 800, 893],
  ] as const)(
    'keeps the panel through a press on %s (O418)',
    async (_, on, clientX, clientY) => {
      const host = await page('button')
      const pressed = laidOut(host)[on]
      const tile = await openTile(host, 0)
      await pressOn(pressed, { clientX, clientY })
      expect(panelIn(tile)).not.toBeNull()
    },
  )

  // The root's blank space is pressed 700 px down the window: inside the
  // window less its scrollbars, and below 585 px, where the root's client
  // height ends counted from its own box, which the scroll moved up.
  it.each([
    ['main’s blank space beside its scrollbar', 'main', 1420, 450],
    ['the root’s blank space, the document scrolled', 'root', 800, 700],
    ['the page’s heading', 'heading', 400, 40],
  ] as const)(
    'closes on a press on %s (O418)',
    async (_, on, clientX, clientY) => {
      const host = await page('button')
      const pressed = laidOut(host)[on]
      const tile = await openTile(host, 0)
      await pressOn(pressed, { clientX, clientY })
      expect(panelIn(tile)).toBeNull()
    },
  )

  // A strip is blank space where its scroller does not scroll that way,
  // though it scrolls the other.
  it.each([
    ['main’s right, scrolling only across', 'main', 1432, 450, 'across'],
    ['main’s foot, scrolling only down', 'main', 800, 893, 'down'],
    ['the root’s right, scrolling only across', 'root', 1432, 450, 'across'],
    ['the root’s foot, scrolling only down', 'root', 800, 893, 'down'],
  ] as const)(
    'closes on a press on %s (O418)',
    async (_, on, clientX, clientY, way) => {
      const host = await page('button')
      const pressed = laidOut(host, {
        down: way === 'down',
        across: way === 'across',
      })[on]
      const tile = await openTile(host, 0)
      await pressOn(pressed, { clientX, clientY })
      expect(panelIn(tile)).toBeNull()
    },
  )

  it('saves what is typed while a close’s save is out before it closes', async () => {
    const first = deferred<metadata.PatchResult>()
    const again = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(again.promise)
    const { host, tile, field } = await typedIn('A')
    await pressOn(headingOf(host))
    expect(calls()).toEqual([['gotoubun-v01', { title: 'A' }]])
    expect(document.activeElement).toBe(field)
    await typeInto(field, 'AB')

    await flush(() => {
      first.resolve(stored('A'))
    })
    await flush()
    expect({ drawn: panelIn(tile) !== null, calls: calls() }).toEqual({
      drawn: true,
      calls: [
        ['gotoubun-v01', { title: 'A' }],
        ['gotoubun-v01', { title: 'AB' }],
      ],
    })

    await flush(() => {
      again.resolve(stored('AB'))
    })
    await flush()
    expect({ drawn: panelIn(tile) !== null, calls: calls().length }).toEqual({
      drawn: false,
      calls: 2,
    })
  })

  /**
   * The field's own Escape withdraws the ask a waiting close made, so the
   * save out answers `true` with newer text unsent in the field.
   */
  it('saves what is typed after an Escape in the field while a close waits on the field’s own save', async () => {
    const first = deferred<metadata.PatchResult>()
    const again = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(again.promise)
    const { host, tile, field } = await typedIn('A')
    await key({ key: 'Enter' })
    expect(calls(), 'the field’s own save').toEqual([
      ['gotoubun-v01', { title: 'A' }],
    ])
    await pressOn(headingOf(host))
    await pressEscape()
    expect(field.value, 'the title being sent, put back').toBe('A')
    await typeInto(field, 'AB')
    expect(
      { drawn: panelIn(tile) !== null, calls: calls().length },
      'before the save lands',
    ).toEqual({ drawn: true, calls: 1 })

    await flush(() => {
      first.resolve(stored('A'))
    })
    await flush()
    expect({ drawn: panelIn(tile) !== null, calls: calls() }).toEqual({
      drawn: true,
      calls: [
        ['gotoubun-v01', { title: 'A' }],
        ['gotoubun-v01', { title: 'AB' }],
      ],
    })

    await flush(() => {
      again.resolve(stored('AB'))
    })
    await flush()
    expect({ drawn: panelIn(tile) !== null, calls: calls().length }).toEqual({
      drawn: false,
      calls: 2,
    })
  })

  it('puts the stored title back on an Escape in the field once the save out has failed, and closes on the next', async () => {
    const save = deferred<metadata.PatchResult>()
    // A second send is held rather than answered, so it is counted.
    vi.mocked(metadata.patchWork)
      .mockReturnValueOnce(save.promise)
      .mockReturnValueOnce(deferred<metadata.PatchResult>().promise)
    const { tile, field } = await typedIn('A')
    await key({ key: 'Enter' })
    await typeInto(field, 'AB')
    await pressEscape()
    await flush(() => {
      save.reject(new Error('/api/library/works/gotoubun-v01: 500'))
    })
    await flush()
    // The fixture tells: the field, focused, holds the title that failed,
    // and the failure is under it.
    expect({
      value: field.value,
      focused: document.activeElement === field,
      failure: tile.querySelector('.tile-panel p.failure')?.textContent,
    }).toEqual({
      value: 'A',
      focused: true,
      failure: '/api/library/works/gotoubun-v01: 500',
    })

    await pressEscape()
    expect({
      open: panelIn(tile) !== null,
      value: field.value,
      calls: calls().length,
    }).toEqual({ open: true, value: 'Go-Toubun no Hanayome v01', calls: 1 })

    await pressEscape()
    expect({ open: panelIn(tile) !== null, calls: calls().length }).toEqual({
      open: false,
      calls: 1,
    })
  })

  it('stays open with the unwritten note when the save a close waits on is not written beside the library, and closes on the next press', async () => {
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const { host, tile } = await typedIn()
    await pressOn(headingOf(host))
    await flush(() => {
      save.resolve({ ...stored(renamed), persisted: false, why: ['disk full'] })
    })
    await flush()
    expect({
      open: panelIn(tile) !== null,
      note: tile.querySelector('.tile-panel .unwritten li')?.textContent,
    }).toEqual({ open: true, note: 'disk full' })

    await pressOn(headingOf(host))
    expect({ open: panelIn(tile) !== null, calls: calls().length }).toEqual({
      open: false,
      calls: 1,
    })
  })

  it('keeps an on-select panel with the unwritten note when the save a move waits on is not written beside the library, and moves on the next', async () => {
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const host = await page('on-select')
    const [first, second] = tilesOf(host)
    await hoverOn(linkOf(first))
    const field = fieldOf(first)
    await focusOn(field)
    await typeInto(field, renamed)
    await flush(() => {
      field.blur()
    })
    await hoverOn(linkOf(second))
    await flush(() => {
      save.resolve({ ...stored(renamed), persisted: false, why: ['disk full'] })
    })
    await flush()
    expect({
      first: panelIn(first) !== null,
      second: panelIn(second) !== null,
      note: first.querySelector('.tile-panel .unwritten li')?.textContent,
    }).toEqual({ first: true, second: false, note: 'disk full' })

    await hoverOn(linkOf(second))
    expect({
      first: panelIn(first) !== null,
      second: panelIn(second) !== null,
      calls: calls().length,
    }).toEqual({ first: false, second: true, calls: 1 })
  })

  it('leaves focus where it was moved while an on-select panel’s Escape close waited on the save out', async () => {
    const save = deferred<metadata.PatchResult>()
    vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
    const host = await page('on-select')
    const [tile] = tilesOf(host)
    await hoverOn(linkOf(tile))
    const field = fieldOf(tile)
    await focusOn(field)
    await typeInto(field, renamed)
    await key({ key: 'Enter' })
    // The field's own Escape, then the close, which waits on the save.
    await pressEscape()
    await pressEscape()
    expect(panelIn(tile), 'while the save is out').not.toBeNull()
    await focusOn(viewOf(host))

    await flush(() => {
      save.resolve(stored(renamed))
    })
    await flush()
    expect(panelIn(tile)).toBeNull()
    expect(document.activeElement).toBe(viewOf(host))
  })

  it.each([
    [
      '↓ Download, inside the panel',
      (tile: Element) => focusOn(downloadIn(tile)),
    ],
    [
      'the page’s body, the field left',
      (tile: Element) =>
        flush(() => {
          fieldOf(tile).blur()
        }),
    ],
  ] as const)(
    'sends focus to i once an Escape’s close has waited on the save out, focus having moved to %s',
    async (_, move) => {
      const save = deferred<metadata.PatchResult>()
      vi.mocked(metadata.patchWork).mockReturnValueOnce(save.promise)
      const { tile } = await typedIn()
      await key({ key: 'Enter' })
      await pressEscape()
      await pressEscape()
      expect(panelIn(tile), 'while the save is out').not.toBeNull()
      await move(tile)
      expect(document.activeElement, 'moved').not.toBe(fieldOf(tile))

      await flush(() => {
        save.resolve(stored(renamed))
      })
      await flush()
      expect(panelIn(tile)).toBeNull()
      expect(document.activeElement).toBe(iOf(tile))
    },
  )

  it('sends focus to i on an Escape from its tile’s link', async () => {
    const host = await page('button')
    const tile = await openTile(host, 0)
    await focusOn(linkOf(tile))
    expect(panelIn(tile), 'focus on the link, outside the panel').not.toBeNull()
    await pressEscape()
    expect(panelIn(tile)).toBeNull()
    expect(document.activeElement).toBe(iOf(tile))
  })

  it('sends focus to i once a click on it has closed the panel, where the click did not focus it', async () => {
    const host = await page('button')
    const tile = await openTile(host, 0)
    await focusOn(fieldOf(tile))
    await press(iOf(tile))
    expect(panelIn(tile)).toBeNull()
    expect(document.activeElement).toBe(iOf(tile))
  })

  it('sends a failed title again for no pointer entering another on-select tile, and moves once the field holds the stored title', async () => {
    vi.mocked(metadata.patchWork).mockRejectedValue(
      new Error('/api/library/works/gotoubun-v01: 500'),
    )
    const host = await page('on-select')
    const [first, second] = tilesOf(host)
    await hoverOn(linkOf(first))
    const field = fieldOf(first)
    await focusOn(field)
    await typeInto(field, renamed)
    await flush(() => {
      field.blur()
    })
    // The fixture tells: the save failed, and focus is off the panel.
    expect({
      calls: calls().length,
      failure: first.querySelector('.tile-panel p.failure')?.textContent,
      inPanel: panelIn(first)?.contains(document.activeElement),
    }).toEqual({
      calls: 1,
      failure: '/api/library/works/gotoubun-v01: 500',
      inPanel: false,
    })

    await hoverOn(linkOf(second))
    expect({
      first: panelIn(first) !== null,
      second: panelIn(second) !== null,
      calls: calls().length,
    }).toEqual({ first: true, second: false, calls: 1 })

    // Escape puts the stored title back, so nothing is left to send.
    await focusOn(field)
    await pressEscape()
    await focusOn(viewOf(host))
    await hoverOn(linkOf(second))
    expect({
      first: panelIn(first) !== null,
      second: panelIn(second) !== null,
      calls: calls().length,
    }).toEqual({ first: false, second: true, calls: 1 })
  })
  it('gives focus to the page’s main when an Undo pressed on a volume empties it, so its tile and panel leave the grid', async () => {
    // The volume holds only the file a Split sent back from volume 1. The
    // Undo joins it to volume 1 again, and the derive empties the volume and
    // deletes its work: the series read after has no volume 3, and volume
    // 3's read is refused.
    let undone = false
    vi.mocked(library.work).mockImplementation(async (slug) => {
      if (slug !== 'gotoubun-v03')
        return { ...work(), alignments: [], series: null }
      if (undone)
        throw new Error(
          '/api/library/works/gotoubun-v03: 404 {"error":"there is no work gotoubun-v03"}',
        )
      return {
        ...third,
        series: null,
        alignments: [],
        kept_apart: [
          {
            id: 9,
            split: 9,
            series: 'Go-Toubun no Hanayome',
            volume: 1,
            slug: 'gotoubun-v01',
          },
        ],
      }
    })
    vi.mocked(matches.undoSplit).mockImplementation(async () => {
      undone = true
      vi.mocked(library.oneSeries).mockResolvedValue({
        series: card(),
        works: [work()],
      })
      return { derive: emptyDerive }
    })
    const host = await page('button')
    const tile = await openTile(host, 1)
    const undo = need(
      tile.querySelector<HTMLButtonElement>('button[name="undo-split"]'),
      'Undo',
    )
    await focusOn(undo)
    await press(undo)
    await land()
    expect(tilesOf(host)).toHaveLength(1)
    expect(document.activeElement).toBe(host.querySelector('.library > main'))
  })
})

describe('Series, header cover popover', () => {
  const views = (): Read<unknown>[] => [
    gridRead(undefined),
    homeRead(undefined),
    searchRead('gotoubun', undefined),
  ]

  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(library.grid).mockResolvedValue({ series: [], unfiled: [] })
    vi.mocked(library.home).mockResolvedValue({
      continuing: [],
      added: [],
      read: [],
    })
    vi.mocked(library.search).mockResolvedValue({
      series: [],
      unfiled: [],
      query: 'gotoubun',
    })
    vi.mocked(library.oneSeries).mockReset()
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: card(),
      works: [work()],
    })
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  async function mountHeader(
    me?: Me,
    entry = '/series/7',
  ): Promise<HTMLElement> {
    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(
        <BrowsePrefsContext.Provider
          value={{ ...browseModule.defaults, layout: 'table' }}
        >
          <BrowseControlsContext.Provider
            value={{ change: () => {}, reset: () => {} }}
          >
            <GateContext.Provider
              value={me ? { who: me, signOut: () => {} } : undefined}
            >
              <MemoryRouter initialEntries={[entry]}>
                <Routes>
                  <Route path="/series/:id" element={<Series />} />
                </Routes>
              </MemoryRouter>
            </GateContext.Provider>
          </BrowseControlsContext.Provider>
        </BrowsePrefsContext.Provider>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    if (!host) throw new Error('nothing mounted')
    return host
  }

  it('omits the Cover button in .page-head for non-admins and unauthenticated viewers', async () => {
    const readerHost = await mountHeader(who({ admin: false }))
    expect(readerHost.querySelector('.page-head .view-button')).not.toBeNull()
    expect(
      readerHost.querySelector('.page-head .series-cover-button'),
    ).toBeNull()
    expect(
      [...readerHost.querySelectorAll('.page-head button[aria-expanded]')].map(
        (b) => b.textContent,
      ),
    ).toEqual(['View'])

    const anonHost = await mountHeader(undefined)
    expect(anonHost.querySelector('.page-head .series-cover-button')).toBeNull()
  })

  it.each([
    ['draws the library-scoped volume cover after a reset', false],
    [
      'draws a concurrently restored cover after an identical scoped refresh',
      true,
    ],
  ])('%s', async (_name, restored) => {
    const customCover = '/api/library/series/7/cover?v=custom'
    const globalCover = '/api/works/other-library/raw/pages/0/thumb?v=global'
    const scopedCover = '/api/works/this-library/raw/pages/0/thumb?v=scoped'
    const refreshed = deferred<SeriesPage>()
    const initial = {
      series: card({ cover: customCover, custom_cover: true }),
      works: [work()],
    }
    vi.mocked(library.oneSeries)
      .mockResolvedValueOnce(initial)
      .mockReturnValueOnce(refreshed.promise)
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(
          JSON.stringify({ cover: globalCover, custom_cover: false }),
        ),
      )
    vi.stubGlobal('fetch', fetchMock)

    const host = await mountHeader(who({ admin: true }), '/series/7?library=3')
    const coverButton = host.querySelector<HTMLButtonElement>(
      '.series-cover-button',
    )!
    await press(coverButton)
    const panel = document.getElementById(
      coverButton.getAttribute('aria-controls')!,
    )!
    const preview = () =>
      panel.querySelector('.series-cover-preview img')?.getAttribute('src')
    const actions = () =>
      Array.from(
        panel.querySelectorAll('button'),
        (button) => button.textContent,
      )
    expect(preview()).toContain(customCover)

    const reset = [...panel.querySelectorAll('button')].find(
      (button) => button.textContent === 'Reset to volume cover',
    )!
    await press(reset)
    await land()

    expect(fetchMock).toHaveBeenCalledWith(
      '/api/library/series/7/cover',
      expect.objectContaining({ method: 'DELETE' }),
    )
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([
      [7, 3],
      [7, 3],
    ])
    expect(preview()).toBeUndefined()
    expect(actions()).toEqual(['Upload cover'])

    await flush(() => {
      refreshed.resolve({
        series: restored
          ? { ...initial.series }
          : card({ cover: scopedCover, custom_cover: false }),
        works: [work()],
      })
    })
    await land()
    expect(preview()).toEqual(
      expect.stringContaining(restored ? customCover : scopedCover),
    )
    expect(actions()).toEqual(
      restored ? ['Replace cover', 'Reset to volume cover'] : ['Upload cover'],
    )
  })

  it('renders Cover beside ViewMenu for admins, uploads and resets with invalidateLibraryViews, shows alerts, and closes on Escape / outside click', async () => {
    await readSet(views())
    vi.mocked(library.oneSeries).mockClear()

    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(
          JSON.stringify({
            cover: '/api/library/series/7/cover?v=custom1',
            custom_cover: true,
          }),
          { status: 200 },
        ),
      )
      .mockResolvedValueOnce(
        new Response(JSON.stringify({ error: 'unsupported media' }), {
          status: 415,
          headers: { 'content-type': 'application/json' },
        }),
      )
      .mockResolvedValueOnce(
        new Response(
          JSON.stringify({
            cover: '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1',
            custom_cover: false,
          }),
          { status: 200 },
        ),
      )
    vi.stubGlobal('fetch', fetchMock)

    const host = await mountHeader(who({ admin: true }))
    vi.mocked(library.oneSeries).mockClear()
    const headButtons = [
      ...host.querySelectorAll('.page-head button[aria-expanded]'),
    ]
    expect(headButtons.map((b) => b.textContent)).toEqual(['Cover', 'View'])

    const coverBtn = host.querySelector<HTMLButtonElement>(
      '.page-head .series-cover-button',
    )!
    const panel = document.getElementById(
      coverBtn.getAttribute('aria-controls') ?? '',
    )!
    expect(panel.hidden).toBe(true)

    await press(coverBtn)
    expect(panel.hidden).toBe(false)
    expect(
      panel.querySelector('.series-cover-preview img')?.getAttribute('src'),
    ).toContain('/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1')
    expect(
      [...panel.querySelectorAll('button')].map((b) => b.textContent),
    ).toEqual(['Upload cover'])

    const input = panel.querySelector<HTMLInputElement>('input[type="file"]')!
    expect(input.accept).toBe(CUSTOM_COVER_ACCEPT)

    // > 16 MiB rejected client-side with role="alert" before fetch.
    const oversized = new File(['x'], 'big.png', { type: 'image/png' })
    Object.defineProperty(oversized, 'size', {
      value: MAX_CUSTOM_COVER_BYTES + 1,
      configurable: true,
    })
    Object.defineProperty(input, 'files', {
      value: [oversized],
      configurable: true,
    })
    await flush(() => {
      input.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(fetchMock).not.toHaveBeenCalled()
    expect(panel.querySelector('[role="alert"]')?.textContent).toMatch(/16 MiB/)

    // Valid upload sends PUT, invalidates library views, and triggers Series reload.
    vi.mocked(library.oneSeries).mockResolvedValueOnce({
      series: card({
        cover: '/api/library/series/7/cover?v=custom1',
        custom_cover: true,
      }),
      works: [work()],
    })
    const file = new File(['png'], 'cover.png', { type: 'image/png' })
    Object.defineProperty(input, 'files', { value: [file], configurable: true })
    await flush(() => {
      input.dispatchEvent(new Event('change', { bubbles: true }))
    })
    await land()

    expect(fetchMock).toHaveBeenCalledTimes(1)
    const [putUrl, putInit] = fetchMock.mock.calls[0] as [string, RequestInit]
    expect(putUrl).toBe('/api/library/series/7/cover')
    expect(putInit.method).toBe('PUT')
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([[7, undefined]])
    expect(views().map((r) => entryOf(r)?.stale)).toEqual([true, true, true])
    expect(
      panel.querySelector('.series-cover-preview img')?.getAttribute('src'),
    ).toContain('/api/library/series/7/cover?v=custom1')
    expect(
      [...panel.querySelectorAll('button')].map((b) => b.textContent),
    ).toEqual(['Replace cover', 'Reset to volume cover'])

    // Server upload error shows role="alert".
    Object.defineProperty(input, 'files', {
      value: [
        new File(['bad'], 'bad.bin', { type: 'application/octet-stream' }),
      ],
      configurable: true,
    })
    await flush(() => {
      input.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(panel.querySelector('[role="alert"]')?.textContent).toBe(
      'unsupported media',
    )

    // Reset sends DELETE, reloads series, and removes Reset button.
    vi.mocked(library.oneSeries).mockResolvedValueOnce({
      series: card({
        cover: '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1',
        custom_cover: false,
      }),
      works: [work()],
    })
    const resetBtn = [...panel.querySelectorAll('button')].find(
      (b) => b.textContent === 'Reset to volume cover',
    )!
    await press(resetBtn)
    await land()

    expect(fetchMock).toHaveBeenCalledTimes(3)
    const [delUrl, delInit] = fetchMock.mock.calls[2] as [string, RequestInit]
    expect(delUrl).toBe('/api/library/series/7/cover')
    expect(delInit.method).toBe('DELETE')
    expect(vi.mocked(library.oneSeries).mock.calls).toEqual([
      [7, undefined],
      [7, undefined],
    ])
    expect(
      [...panel.querySelectorAll('button')].map((b) => b.textContent),
    ).toEqual(['Upload cover'])

    // Escape closes popover and returns focus to Cover button.
    await flush(() => {
      document.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
      )
    })
    expect(panel.hidden).toBe(true)
    expect(document.activeElement).toBe(coverBtn)

    // Reopen and close on outside click.
    await press(coverBtn)
    expect(panel.hidden).toBe(false)
    await flush(() => {
      host
        .querySelector('.page-head h1')
        ?.dispatchEvent(new Event('pointerdown', { bubbles: true }))
    })
    expect(panel.hidden).toBe(true)
  })

  it('keeps in-flight series cover writes, scoped resets, and failures across Select and layout switches', async () => {
    const customCover = '/api/library/series/7/cover?v=custom'
    const globalCover = '/api/works/other-library/raw/pages/0/thumb?v=global'
    const scopedCover = '/api/works/this-library/raw/pages/0/thumb?v=scoped'
    const deleteResponse = deferred<Response>()
    const failedUpload = deferred<Response>()
    const secondUpload = deferred<Response>()
    const refreshed = deferred<SeriesPage>()

    vi.mocked(library.oneSeries)
      .mockResolvedValueOnce({
        series: card({ cover: customCover, custom_cover: true }),
        works: [work()],
      })
      .mockReturnValueOnce(refreshed.promise)
    const fetchMock = vi
      .fn()
      .mockReturnValueOnce(deleteResponse.promise)
      .mockReturnValueOnce(failedUpload.promise)
      .mockReturnValueOnce(secondUpload.promise)
    vi.stubGlobal('fetch', fetchMock)

    const renderWithLayout = (layout: 'grid' | 'table') => (
      <BrowsePrefsContext.Provider value={{ ...browseModule.defaults, layout }}>
        <BrowseControlsContext.Provider
          value={{ change: () => {}, reset: () => {} }}
        >
          <GateContext.Provider
            value={{ who: who({ admin: true }), signOut: () => {} }}
          >
            <MemoryRouter initialEntries={['/series/7?library=3']}>
              <Routes>
                <Route path="/series/:id" element={<Series />} />
              </Routes>
            </MemoryRouter>
          </GateContext.Provider>
        </BrowseControlsContext.Provider>
      </BrowsePrefsContext.Provider>
    )

    let host!: HTMLElement
    await act(async () => {
      host = mount(renderWithLayout('grid'))
      await Promise.resolve()
      await Promise.resolve()
    })

    const openPopover = async () => {
      const btn = host.querySelector<HTMLButtonElement>('.series-cover-button')!
      await press(btn)
      return document.getElementById(btn.getAttribute('aria-controls')!)!
    }
    const selectButton = () =>
      host.querySelector<HTMLButtonElement>('.select-entry')!

    // Start reset in grid layout, enter and cancel Select while still in flight.
    let panel = await openPopover()
    const resetBtn = [...panel.querySelectorAll('button')].find(
      (b) => b.textContent === 'Reset to volume cover',
    )!
    await press(resetBtn)
    expect(
      [...panel.querySelectorAll('button')].map((b) => [
        b.textContent,
        b.disabled,
      ]),
    ).toEqual([
      ['Replace cover', true],
      ['Resetting…', true],
    ])

    await press(selectButton())
    expect(host.querySelector('.series-cover-button')).toBeNull()
    await press(selectButton())

    panel = await openPopover()
    expect(
      [...panel.querySelectorAll('button')].map((b) => [
        b.textContent,
        b.disabled,
      ]),
    ).toEqual([
      ['Replace cover', true],
      ['Resetting…', true],
    ])

    // A file change while still busy must not launch a concurrent write.
    const busyInput =
      panel.querySelector<HTMLInputElement>('input[type="file"]')!
    Object.defineProperty(busyInput, 'files', {
      value: [new File(['png'], 'dup.png', { type: 'image/png' })],
      configurable: true,
    })
    await flush(() => {
      busyInput.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(fetchMock).toHaveBeenCalledTimes(1)

    // Settle the scoped reset while Select is active; scoped waiting must survive remount.
    await press(selectButton())
    await flush(() => {
      deleteResponse.resolve(
        new Response(
          JSON.stringify({ cover: globalCover, custom_cover: false }),
        ),
      )
    })
    await press(selectButton())

    panel = await openPopover()
    expect(
      panel.querySelector('.series-cover-preview img')?.getAttribute('src'),
    ).toBeUndefined()
    expect(
      [...panel.querySelectorAll('button')].map((b) => b.textContent),
    ).toEqual(['Upload cover'])

    await flush(() => {
      refreshed.resolve({
        series: card({ cover: scopedCover, custom_cover: false }),
        works: [work()],
      })
    })
    expect(
      panel.querySelector('.series-cover-preview img')?.getAttribute('src'),
    ).toContain(scopedCover)

    // A failure arriving while Select is active is visible when Cover reopens.
    const uploadInput =
      panel.querySelector<HTMLInputElement>('input[type="file"]')!
    Object.defineProperty(uploadInput, 'files', {
      value: [new File(['bad'], 'bad.png', { type: 'image/png' })],
      configurable: true,
    })
    await flush(() => {
      uploadInput.dispatchEvent(new Event('change', { bubbles: true }))
    })
    await press(selectButton())
    await flush(() => {
      failedUpload.resolve(
        new Response(JSON.stringify({ error: 'unsupported media' }), {
          status: 415,
          headers: { 'content-type': 'application/json' },
        }),
      )
    })
    await press(selectButton())
    panel = await openPopover()
    expect(panel.querySelector('[role="alert"]')?.textContent).toBe(
      'unsupported media',
    )

    // Switching grid -> table keeps an in-flight upload locked.
    const nextInput =
      panel.querySelector<HTMLInputElement>('input[type="file"]')!
    Object.defineProperty(nextInput, 'files', {
      value: [new File(['png'], 'next.png', { type: 'image/png' })],
      configurable: true,
    })
    await flush(() => {
      nextInput.dispatchEvent(new Event('change', { bubbles: true }))
    })
    await act(async () => {
      rerender(renderWithLayout('table'))
    })
    panel = await openPopover()
    expect(
      [...panel.querySelectorAll('button')].map((b) => [
        b.textContent,
        b.disabled,
      ]),
    ).toEqual([['Uploading…', true]])

    await flush(() => {
      secondUpload.resolve(
        new Response(
          JSON.stringify({ cover: customCover, custom_cover: true }),
        ),
      )
    })
  })

  it('clears a series cover failure after navigating to another series and back', async () => {
    vi.mocked(library.oneSeries)
      .mockResolvedValueOnce({
        series: card({ id: 7, custom_cover: true }),
        works: [work()],
      })
      .mockResolvedValueOnce({
        series: card({ id: 8, title: 'Other Series', custom_cover: false }),
        works: [work({ id: 2, slug: 'other-v01' })],
      })
      .mockResolvedValueOnce({
        series: card({ id: 7, custom_cover: true }),
        works: [work()],
      })
    vi.stubGlobal(
      'fetch',
      vi.fn(() =>
        Promise.resolve(
          new Response(JSON.stringify({ error: 'reset failed' }), {
            status: 500,
            headers: { 'content-type': 'application/json' },
          }),
        ),
      ),
    )

    let nav!: ReturnType<typeof useNavigate>
    function Nav() {
      nav = useNavigate()
      return null
    }
    let host!: HTMLElement
    await act(async () => {
      host = mount(
        <BrowsePrefsContext.Provider
          value={{ ...browseModule.defaults, layout: 'grid' }}
        >
          <BrowseControlsContext.Provider
            value={{ change: () => {}, reset: () => {} }}
          >
            <GateContext.Provider
              value={{ who: who({ admin: true }), signOut: () => {} }}
            >
              <MemoryRouter initialEntries={['/series/7']}>
                <Nav />
                <Routes>
                  <Route path="/series/:id" element={<Series />} />
                </Routes>
              </MemoryRouter>
            </GateContext.Provider>
          </BrowseControlsContext.Provider>
        </BrowsePrefsContext.Provider>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })

    const openPopover = async () => {
      const btn = host.querySelector<HTMLButtonElement>('.series-cover-button')!
      await press(btn)
      return document.getElementById(btn.getAttribute('aria-controls')!)!
    }

    let panel = await openPopover()
    const resetBtn = [...panel.querySelectorAll('button')].find(
      (b) => b.textContent === 'Reset to volume cover',
    )!
    await press(resetBtn)
    expect(panel.querySelector('[role="alert"]')?.textContent).toBe(
      'reset failed',
    )

    await act(async () => {
      void nav('/series/8')
      await Promise.resolve()
      await Promise.resolve()
    })
    await act(async () => {
      void nav('/series/7')
      await Promise.resolve()
      await Promise.resolve()
    })

    panel = await openPopover()
    expect(panel.querySelector('[role="alert"]')).toBeNull()
  })
})
