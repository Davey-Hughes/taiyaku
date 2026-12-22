import { describe, expect, it, vi } from 'vitest'
import { Unauthenticated } from '../src/api'
import {
  coverSizes,
  coverSources,
  type EditionCard,
  firstScreenCovers,
  grid,
  home,
  libraryParam,
  markCovers,
  narrowedTo,
  narrowParam,
  oneSeries,
  readerPath,
  sameNarrow,
  search,
  searchTilesOf,
  type SeriesCard,
  sortedTiles,
  status,
  type Tile,
  tileMatchesChip,
  tilesOf,
  unreadable,
  withView,
  work,
  type WorkCard,
} from '../src/library'
import { PHONE_LAYOUT_PARTS } from '../src/phoneLayout'

const edition = (over: Partial<EditionCard> = {}): EditionCard => ({
  key: 'raw',
  label: 'Manga (RAW)',
  members: 1,
  pages: 180,
  missing: 0,
  cover: '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1',
  ...over,
})

const workCard = (over: Partial<WorkCard> = {}): WorkCard => ({
  id: 1,
  slug: 'gotoubun-v01',
  title: 'Go-Toubun no Hanayome v01',
  volume: 1,
  aligned: false,
  pages: 180,
  editions: [edition()],
  opens: 'raw',
  unread: true,
  ...over,
})

const card = (over: Partial<SeriesCard> = {}): SeriesCard => ({
  id: 1,
  title: 'A Series',
  works: 3,
  editions: 3,
  aligned: 0,
  added: 10,
  unread: 3,
  cover: '/api/works/a-series-v01/raw/pages/0/thumb?v=c0ffee-0-1',
  ...over,
})

const seriesTile = (over: Partial<SeriesCard> = {}): Tile => ({
  kind: 'series',
  series: card(over),
})

const bookTile = (over: Partial<WorkCard> = {}): Tile => ({
  kind: 'book',
  work: workCard(over),
})

/** Each tile as its kind and its series' or work's id. */
const idsOf = (tiles: readonly Tile[]) =>
  tiles.map((t) =>
    t.kind === 'series' ? `series ${t.series.id}` : `book ${t.work.id}`,
  )

/** Each tile as its kind and its title. */
const titlesOf = (tiles: readonly Tile[]) =>
  tiles.map((t) =>
    t.kind === 'series' ? `series ${t.series.title}` : `book ${t.work.title}`,
  )

const json = (body: unknown) =>
  new Response(JSON.stringify(body), {
    status: 200,
    headers: { 'content-type': 'application/json' },
  })

describe('the browse client', () => {
  it('marks the selected works and series together in the requested scope', async () => {
    const fetchMock = vi.fn(() => new Response(null, { status: 204 }))
    vi.stubGlobal('fetch', fetchMock)

    await markCovers('read', new Set(['book:7', 'series:7', 'book:8']), {
      library: 7,
    })
    expect(fetchMock).toHaveBeenCalledExactlyOnceWith(
      '/api/library/marks?library=7',
      {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ action: 'read', works: [7, 8], series: [7] }),
      },
    )

    fetchMock.mockClear()
    await markCovers('unread', new Set(['series:7']))
    expect(fetchMock).toHaveBeenCalledExactlyOnceWith('/api/library/marks', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ action: 'unread', works: [], series: [7] }),
    })
  })

  it('rejects a stale selection when the marks endpoint returns 409', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(() => new Response(null, { status: 409 })),
    )
    await expect(
      markCovers('read', new Set(['book:7']), { library: 7 }),
    ).rejects.toThrow(/: 409/)
  })

  it('asks for the grid without a library, and with one', async () => {
    // A fresh `Response` per call, not `mockResolvedValue` with one shared
    // instance: `Response.json()` consumes its body stream, so the same
    // instance returned to two `getJson` calls throws "Body is unusable" on
    // the second read rather than exercising the second assertion.
    const fetchMock = vi
      .fn()
      .mockImplementation(() =>
        Promise.resolve(json({ series: [], unfiled: [] })),
      )
    vi.stubGlobal('fetch', fetchMock)

    await grid()
    expect(fetchMock.mock.calls[0]?.[0]).toBe('/api/library/series')
    await grid({ library: 7 })
    expect(fetchMock.mock.calls[1]?.[0]).toBe('/api/library/series?library=7')
  })

  // `oneSeries` and `search` are mocked in the tests of their callers,
  // `Series.test.tsx`, `searchHits.test.tsx` and `Library.test.tsx`, so the
  // requests they make are pinned here. Same shape as `grid`'s own test
  // above: the endpoint hit and, for `search`, the escaping `work`'s test
  // already pins for its own path segment.
  it('asks for one series by id', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValue(json({ series: card(), works: [] }))
    vi.stubGlobal('fetch', fetchMock)
    await oneSeries(7)
    expect(fetchMock.mock.calls[0]?.[0]).toBe('/api/library/series/7')
  })

  it('escapes a search query rather than pasting it into the URL', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValue(json({ series: [], unfiled: [], query: 'a b' }))
    vi.stubGlobal('fetch', fetchMock)
    await search('a b')
    expect(fetchMock.mock.calls[0]?.[0]).toBe('/api/library/search?q=a%20b')
  })

  // The search path already carries a query, so the library joins it with
  // `&`: a second `?` would make it part of `q`.
  it('narrows a search to a library, after the query', async () => {
    const fetchMock = vi
      .fn()
      .mockImplementation(() =>
        Promise.resolve(json({ series: [], unfiled: [], query: 'a b' })),
      )
    vi.stubGlobal('fetch', fetchMock)
    await search('a b', { library: 7 })
    expect(fetchMock.mock.calls[0]?.[0]).toBe(
      '/api/library/search?q=a%20b&library=7',
    )
  })

  it('asks for the home lists without a library, and with one', async () => {
    const fetchMock = vi
      .fn()
      .mockImplementation(() =>
        Promise.resolve(json({ continuing: [], added: [], read: [] })),
      )
    vi.stubGlobal('fetch', fetchMock)
    await home()
    expect(fetchMock.mock.calls[0]?.[0]).toBe('/api/library/home')
    await home({ library: 7 })
    expect(fetchMock.mock.calls[1]?.[0]).toBe('/api/library/home?library=7')
  })

  it('escapes a slug rather than pasting it into the path', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValue(json({ id: 1, slug: 'a b', alignments: [] }))
    vi.stubGlobal('fetch', fetchMock)
    await work('a b')
    expect(fetchMock.mock.calls[0]?.[0]).toBe('/api/library/works/a%20b')
  })

  it('routes a 401 through the one place that notices it', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValue(new Response(null, { status: 401 })),
    )
    await expect(status()).rejects.toBeInstanceOf(Unauthenticated)
  })

  it('reports a failing status by its code rather than parsing the body', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValue(new Response('boom', { status: 500 })),
    )
    await expect(status()).rejects.toThrow(/500/)
  })

  it("tilesOf lists the series in the answer's order, then its works in no series in theirs", () => {
    const tiles = tilesOf({
      series: [card({ id: 2 }), card({ id: 1 })],
      unfiled: [workCard({ id: 9 }), workCard({ id: 4 })],
    })
    expect(idsOf(tiles)).toEqual(['series 2', 'series 1', 'book 9', 'book 4'])
  })

  describe('searchTilesOf', () => {
    it('interleaves series and unfiled works according to order', () => {
      const tiles = searchTilesOf({
        query: 'oshi',
        series: [
          card({ id: 1, title: 'Alpha Weak' }),
          card({ id: 2, title: 'Beta Mid' }),
        ],
        unfiled: [
          workCard({ id: 10, slug: 'zeta-exact', title: 'Zeta Exact' }),
          workCard({ id: 11, slug: 'gamma-word', title: 'Gamma Word' }),
        ],
        order: [
          { kind: 'unfiled', slug: 'zeta-exact' },
          { kind: 'series', id: 2 },
          { kind: 'unfiled', slug: 'gamma-word' },
          { kind: 'series', id: 1 },
        ],
      })
      expect(idsOf(tiles)).toEqual([
        'book 10',
        'series 2',
        'book 11',
        'series 1',
      ])
    })

    it('falls back to server series-then-unfiled order without alphabetical re-sorting when order is absent', () => {
      const tiles = searchTilesOf({
        query: 'q',
        series: [
          card({ id: 7, title: 'Zeta' }),
          card({ id: 3, title: 'Alpha' }),
        ],
        unfiled: [
          workCard({ id: 20, slug: 'solo-b', title: 'Solo B' }),
          workCard({ id: 15, slug: 'solo-a', title: 'Solo A' }),
        ],
      })
      expect(idsOf(tiles)).toEqual([
        'series 7',
        'series 3',
        'book 20',
        'book 15',
      ])
    })

    it('ignores duplicate or unknown refs and appends omitted leftovers in server order', () => {
      const tiles = searchTilesOf({
        query: 'q',
        series: [
          card({ id: 1, title: 'First' }),
          card({ id: 2, title: 'Omitted Series' }),
        ],
        unfiled: [
          workCard({ id: 10, slug: 'first-book', title: 'First Book' }),
          workCard({ id: 11, slug: 'omitted-book', title: 'Omitted Book' }),
        ],
        order: [
          { kind: 'unfiled', slug: 'first-book' },
          { kind: 'series', id: 999 },
          { kind: 'series', id: 1 },
          { kind: 'unfiled', slug: 'first-book' },
          { kind: 'unfiled', slug: 'unknown-slug' },
          { kind: 'series', id: 1 },
        ],
      })
      expect(idsOf(tiles)).toEqual([
        'book 10',
        'series 1',
        'series 2',
        'book 11',
      ])
    })

    it('falls back on null or non-array order and ignores null or unknown kind entries', () => {
      const base = {
        query: 'q',
        series: [card({ id: 1, title: 'Series 1' })],
        unfiled: [
          workCard({ id: 10, slug: 'first-book', title: 'First Book' }),
          workCard({ id: 11, slug: 'second-book', title: 'Second Book' }),
        ],
      }
      expect(
        idsOf(
          searchTilesOf({
            ...base,
            order: null,
          } as unknown as Parameters<typeof searchTilesOf>[0]),
        ),
      ).toEqual(['series 1', 'book 10', 'book 11'])

      expect(
        idsOf(
          searchTilesOf({
            ...base,
            order: 'series',
          } as unknown as Parameters<typeof searchTilesOf>[0]),
        ),
      ).toEqual(['series 1', 'book 10', 'book 11'])

      expect(
        idsOf(
          searchTilesOf({
            ...base,
            order: [
              null,
              { kind: 'collection', slug: 'second-book' },
              { kind: 'unfiled', slug: 'first-book' },
              { kind: 'series', id: 1 },
            ],
          } as unknown as Parameters<typeof searchTilesOf>[0]),
        ),
      ).toEqual(['book 10', 'series 1', 'book 11'])
    })
  })

  it('the multi-edition chip keeps a series with more editions than works and a book with more than one', () => {
    expect(
      tileMatchesChip(seriesTile({ works: 3, editions: 3 }), 'multi'),
    ).toBe(false)
    expect(
      tileMatchesChip(seriesTile({ works: 3, editions: 4 }), 'multi'),
    ).toBe(true)
    expect(tileMatchesChip(bookTile({ editions: [edition()] }), 'multi')).toBe(
      false,
    )
    expect(
      tileMatchesChip(
        bookTile({ editions: [edition(), edition({ key: 'en' })] }),
        'multi',
      ),
    ).toBe(true)
  })

  it('the unread chip keeps a series nothing of which is started and a book not started', () => {
    expect(tileMatchesChip(seriesTile({ works: 3, unread: 3 }), 'unread')).toBe(
      true,
    )
    expect(tileMatchesChip(seriesTile({ works: 3, unread: 2 }), 'unread')).toBe(
      false,
    )
    expect(tileMatchesChip(bookTile({ unread: true }), 'unread')).toBe(true)
    expect(tileMatchesChip(bookTile({ unread: false }), 'unread')).toBe(false)
  })

  it('all keeps every tile', () => {
    // Each is one the other two chips drop: started, and in one edition.
    expect(tileMatchesChip(seriesTile({ works: 3, unread: 0 }), 'all')).toBe(
      true,
    )
    expect(tileMatchesChip(bookTile({ unread: false }), 'all')).toBe(true)
  })

  it('sorts series and books together by title, a series before a book of the same title', () => {
    const tiles = tilesOf({
      series: [
        card({ id: 1, title: 'Mushishi' }),
        card({ id: 2, title: 'Bone' }),
      ],
      unfiled: [
        workCard({ id: 3, title: 'Akira' }),
        workCard({ id: 4, title: 'Mushishi' }),
      ],
    })
    expect(titlesOf(sortedTiles(tiles, 'title'))).toEqual([
      'book Akira',
      'series Bone',
      'series Mushishi',
      'book Mushishi',
    ])
  })

  it('sorts series and books together by the newest work each holds', () => {
    const tiles = tilesOf({
      series: [card({ id: 1, added: 40 }), card({ id: 2, added: 30 })],
      unfiled: [workCard({ id: 50 }), workCard({ id: 35 })],
    })
    expect(idsOf(sortedTiles(tiles, 'added'))).toEqual([
      'book 50',
      'series 1',
      'book 35',
      'series 2',
    ])
  })

  it("returns a sorted copy, leaving the caller's list as it was", () => {
    const tiles = tilesOf({
      series: [card({ id: 1, added: 5 }), card({ id: 2, added: 9 })],
      unfiled: [workCard({ id: 7 })],
    })
    expect(idsOf(sortedTiles(tiles, 'added'))).toEqual([
      'series 2',
      'book 7',
      'series 1',
    ])
    expect(idsOf(tiles)).toEqual(['series 1', 'series 2', 'book 7'])
  })

  it('sorts by title with a locale comparison rather than code points', () => {
    // `'beta'` vs `'Alpha'` sorts identically under `localeCompare` and under
    // plain code-point order (lowercase `a`-`z` all sort after uppercase
    // `A`-`Z` in both), so it cannot tell `a.title.localeCompare(b.title)`
    // apart from `a.title < b.title`. `'apple'` vs `'Banana'` can: code-point
    // order puts capital `B` (0x42) ahead of lowercase `a` (0x61), so
    // `'Banana' < 'apple'` — the wrong answer — while `localeCompare` gives
    // the alphabetical one, `'apple'` first.
    const tiles = [
      seriesTile({ id: 1, title: 'Banana' }),
      seriesTile({ id: 2, title: 'apple' }),
    ]
    expect(idsOf(sortedTiles(tiles, 'title'))).toEqual(['series 2', 'series 1'])
  })

  it('sorts by title with a digit run read as its number, so v2 comes before v10', () => {
    // As text `Vol 10` sorts before `Vol 2`, because `1` comes before `2`.
    // Series and books are mixed so that neither kind's own order, nor the
    // order they are given in, is the answer.
    const tiles = [
      seriesTile({ id: 1, title: 'Vol 10' }),
      bookTile({ id: 2, title: 'Vol 11' }),
      seriesTile({ id: 3, title: 'Vol 2' }),
      bookTile({ id: 4, title: 'Vol 1' }),
      seriesTile({ id: 5, title: 'Vol 1.10' }),
      bookTile({ id: 6, title: 'Vol 1.5' }),
    ]
    expect(titlesOf(sortedTiles(tiles, 'title'))).toEqual([
      'book Vol 1',
      'book Vol 1.5',
      'series Vol 1.10',
      'series Vol 2',
      'series Vol 10',
      'book Vol 11',
    ])
  })

  describe('readerPath', () => {
    it('opens a work with a book edition in the book reader, and any other in the page reader', () => {
      const book = workCard({
        slug: 'w',
        editions: [edition({ key: 'raw' }), edition({ key: 'en', book: true })],
      })
      expect(readerPath(book)).toBe('/book/w')
      const comic = workCard({ slug: 'w', editions: [edition({ key: 'raw' })] })
      expect(readerPath(comic)).toBe('/read/w')
    })
  })

  describe('unreadable', () => {
    // O62's fixture: a volume with one broken edition and one intact.
    // **Which answer it must give depends on the edition `opens` names
    // (O84):** the guard asks about that one edition, so the same two
    // editions mean different things depending on which of them the reader
    // will open. Both directions are asserted, because a guard that only
    // ever sees one of them is the shape O62 was about.
    it('keeps a volume readable when the edition it opens is the intact one', () => {
      const w = workCard({
        opens: 'en',
        editions: [
          edition({ key: 'raw', missing: 3 }),
          edition({ key: 'en', missing: 0 }),
        ],
      })
      expect(unreadable(w)).toBe(false)
    })

    // **O84 itself.** The same volume, opened at its broken edition. Under an
    // `every` rule this would answer `false` and the reader would be handed a
    // link that fails at the first page — spec C1 §8's exact prohibition.
    it('marks a volume unreadable when the edition it opens has lost its files, even though a sibling is intact', () => {
      const w = workCard({
        opens: 'raw',
        editions: [
          edition({ key: 'raw', missing: 3 }),
          edition({ key: 'en', missing: 0 }),
        ],
      })
      expect(unreadable(w)).toBe(true)
    })

    it('marks a volume unreadable when every edition it holds has lost its files', () => {
      const w = workCard({
        opens: 'raw',
        editions: [
          edition({ key: 'raw', missing: 3 }),
          edition({ key: 'en', missing: 1 }),
        ],
      })
      expect(unreadable(w)).toBe(true)
    })

    // The other mutation O62 names: under an `every` rule, dropping the
    // emptiness guard would leave `[].every(...)` — vacuously `true` — as the
    // whole answer. The `find` form answers `undefined` instead, so the shape
    // is different and the requirement is not: a work with no visible edition
    // at all is a grant hiding everything, a different fact from missing files.
    it('does not call a work with no visible editions unreadable — that is a grant hiding it, not missing files', () => {
      const w = workCard({ editions: [] })
      expect(unreadable(w)).toBe(false)
    })

    // `opens` names an edition this caller cannot see, which happens when the
    // grant hides the hub. The reader is broken there for an unrelated reason
    // — the resolver is never sent that edition — and reporting it as
    // missing-files would be a different wrong answer, not a fix.
    it('does not call a work unreadable when `opens` names no edition it can see', () => {
      const w = workCard({
        opens: 'nothing-here',
        editions: [edition({ key: 'raw', missing: 0 })],
      })
      expect(unreadable(w)).toBe(false)
    })
  })
})

describe('withView', () => {
  it('writes one address for one view, whichever parameter came first', () => {
    const view = { chip: 'unread', sort: 'added' } as const
    expect(
      [
        new URLSearchParams({ library: '1' }),
        new URLSearchParams('library=1&sort=added'),
        new URLSearchParams('sort=title&show=multi&q=x&library=1'),
      ].map((params) => withView(params, view).toString()),
    ).toEqual([
      'library=1&show=unread&sort=added',
      'library=1&show=unread&sort=added',
      'library=1&q=x&show=unread&sort=added',
    ])
  })
})

/**
 * `?library=` as every screen reads it: an id is a positive decimal integer
 * with no leading zero, the form the sidebar's links write, and anything else
 * is no library rather than a number `Number` would make of it.
 */
describe('libraryParam', () => {
  it('reads no value as no narrowing', () => {
    expect(libraryParam(null)).toBeUndefined()
  })

  it('reads a positive integer with no leading zero as that library', () => {
    expect(libraryParam('1')).toBe(1)
    expect(libraryParam('12')).toBe(12)
  })

  it('reads anything else as no library id', () => {
    expect(
      ['abc', '', '0', '01', '-1', '1.5', ' 1', '1e2'].map((raw) => [
        raw,
        libraryParam(raw),
      ]),
    ).toEqual([
      ['abc', 'invalid'],
      ['', 'invalid'],
      ['0', 'invalid'],
      ['01', 'invalid'],
      ['-1', 'invalid'],
      ['1.5', 'invalid'],
      [' 1', 'invalid'],
      ['1e2', 'invalid'],
    ])
  })
})

/**
 * `?library=` and `?group=` as every screen reads them: each value by
 * `libraryParam`'s rule, and the two keys together refused whatever they
 * hold, as the API refuses them.
 */
describe('narrowParam', () => {
  const read = (query: string) => narrowParam(new URLSearchParams(query))

  it('reads a group, a library, or no narrowing', () => {
    expect(read('group=3')).toStrictEqual({ group: 3 })
    expect(read('library=4')).toStrictEqual({ library: 4 })
    expect(read('')).toBeUndefined()
    expect(read('show=unread&sort=added')).toBeUndefined()
  })

  it('reads both keys, whatever their values, and a value that is no id as no narrowing to ask for', () => {
    expect(
      [
        'group=3&library=4',
        'library=4&group=3',
        'library=4&group=',
        'group=0',
        'group=03',
        'group=abc',
        'group=',
        'library=abc',
      ].map((query) => [query, read(query)]),
    ).toEqual([
      ['group=3&library=4', 'invalid'],
      ['library=4&group=3', 'invalid'],
      ['library=4&group=', 'invalid'],
      ['group=0', 'invalid'],
      ['group=03', 'invalid'],
      ['group=abc', 'invalid'],
      ['group=', 'invalid'],
      ['library=abc', 'invalid'],
    ])
  })
})

describe('narrowedTo', () => {
  it('appends the narrowing a path is asked under, after any query it has', () => {
    expect(narrowedTo('/api/library/series', { group: 3 })).toBe(
      '/api/library/series?group=3',
    )
    expect(narrowedTo('/x?a=1', { group: 3 })).toBe('/x?a=1&group=3')
    expect(narrowedTo('/api/library/series', { library: 4 })).toBe(
      '/api/library/series?library=4',
    )
    expect(narrowedTo('/x?a=1', { library: 4 })).toBe('/x?a=1&library=4')
    expect(narrowedTo('/api/library/series')).toBe('/api/library/series')
  })
})

describe('sameNarrow', () => {
  it('is the same narrowing only for the same key and id', () => {
    expect(sameNarrow({ group: 3 }, { library: 3 })).toBe(false)
    expect(sameNarrow({ library: 3 }, { group: 3 })).toBe(false)
    expect(sameNarrow({ group: 3 }, { group: 4 })).toBe(false)
    expect(sameNarrow({ group: 3 }, undefined)).toBe(false)
    expect(sameNarrow(undefined, { library: 3 })).toBe(false)
    expect(sameNarrow({ group: 3 }, { group: 3 })).toBe(true)
    expect(sameNarrow({ library: 3 }, { library: 3 })).toBe(true)
    expect(sameNarrow(undefined, undefined)).toBe(true)
  })
})

/**
 * O133: a library cover is offered at three long edges, each described by its
 * width in a cover's 2:3 box, so the browser picks by the width it is drawn at.
 */
describe('cover sources', () => {
  it('adds 256, 512 and 768 px to the address the server sends, after its version, each described by its width at 2:3', () => {
    expect(
      coverSources(
        '/api/works/go%20toubun/raw%2Fen/pages/0/thumb?v=c0ffee-0-1',
      ),
    ).toEqual({
      src: '/api/works/go%20toubun/raw%2Fen/pages/0/thumb?v=c0ffee-0-1&w=256',
      srcSet:
        '/api/works/go%20toubun/raw%2Fen/pages/0/thumb?v=c0ffee-0-1&w=256 171w, /api/works/go%20toubun/raw%2Fen/pages/0/thumb?v=c0ffee-0-1&w=512 341w, /api/works/go%20toubun/raw%2Fen/pages/0/thumb?v=c0ffee-0-1&w=768 512w',
    })
  })

  it('starts the query on an address that carries none', () => {
    expect(coverSources('/api/works/w/raw/pages/0/thumb')).toEqual({
      src: '/api/works/w/raw/pages/0/thumb?w=256',
      srcSet:
        '/api/works/w/raw/pages/0/thumb?w=256 171w, /api/works/w/raw/pages/0/thumb?w=512 341w, /api/works/w/raw/pages/0/thumb?w=768 512w',
    })
  })
})

/**
 * In the phone layout a cover fills its column, which is narrower than two
 * covers and a gap; beside the sidebar it is the size.
 */
describe('cover sizes', () => {
  const filled = (width: number) =>
    PHONE_LAYOUT_PARTS.map((part) => `${part} ${width}px`).join(', ')
  it.each([
    [144, `${filled(320)}, 144px`],
    [240, `${filled(512)}, 240px`],
  ])('for a %i px cover is %s', (size, sizes) => {
    expect(coverSizes(size)).toBe(sizes)
  })
})

describe('first screen covers', () => {
  it('bounds the covers a first screen can show by the window and the cover size', () => {
    expect(firstScreenCovers(144, 390, 844)).toEqual({ grid: 8, row: 2 })
    expect(firstScreenCovers(144, 1024, 768)).toEqual({ grid: 28, row: 7 })
    expect(firstScreenCovers(240, 200, 300)).toEqual({ grid: 1, row: 1 })
  })
})
