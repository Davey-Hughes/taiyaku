import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import type { Me } from '../src/api'
import {
  type BrowsePrefs,
  BrowsePrefsContext,
  browseModule,
  coverSizeOf,
} from '../src/browseModule'
import { GateContext } from '../src/gate'
import * as library from '../src/library'
import { SeriesGrid } from '../src/SeriesGrid'
import { useCoverSelection } from '../src/useCoverSelection'
import { VolumeTile } from '../src/VolumeTile.tsx'
import { useGridPanel } from '../src/volumeTile'
import { flush, land } from './support/async'
import { GridWithPanel } from './support/grid'
import { mount } from './support/mount'

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  // A book's panel reads its work as it opens.
  work: vi.fn(),
}))

/** The address the server sends for page 0 of `slug`'s `key` edition. */
const coverOf = (slug: string, key: string) =>
  `/api/works/${slug}/${key}/pages/0/thumb?v=c0ffee-0-1`

const edition = (
  slug: string,
  key: string,
  over: Partial<library.EditionCard> = {},
): library.EditionCard => ({
  key,
  label: key,
  members: 1,
  pages: 180,
  missing: 0,
  cover: coverOf(slug, key),
  ...over,
})

/** A work in no series, one edition unless given. */
const book = (over: Partial<library.WorkCard> = {}): library.WorkCard => {
  const slug = over.slug ?? 'a-lamp-alone'
  return {
    id: 1,
    slug,
    title: 'A Lamp Alone',
    volume: null,
    aligned: false,
    pages: 180,
    editions: [edition(slug, 'raw')],
    opens: 'raw',
    unread: true,
    ...over,
  }
}

const series = (
  over: Partial<library.SeriesCard> = {},
): library.SeriesCard => ({
  id: 1,
  title: 'A Series',
  works: 3,
  editions: 3,
  aligned: 0,
  added: 10,
  unread: 3,
  cover: coverOf('a-series-v01', 'raw'),
  ...over,
})

const bookTile = (work: library.WorkCard): library.Tile => ({
  kind: 'book',
  work,
})
const seriesTile = (s: library.SeriesCard): library.Tile => ({
  kind: 'series',
  series: s,
})

/** A reader who may download, and edits nothing. */
const READER: Me = {
  user_id: 1,
  admin: false,
  can_download: true,
  can_stream: true,
  can_stamp: false,
}

/** An administrator, whose book panel draws its editions section and curation link. */
const ADMIN: Me = { ...READER, admin: true }

beforeEach(() => {
  vi.mocked(library.work).mockReset()
  vi.mocked(library.work).mockImplementation(async (slug) => ({
    ...book({ slug }),
    series: null,
    alignments: [],
  }))
})

/**
 * `tiles` drawn for `who`, `READER` unless given, under the default
 * preferences and `prefs`, in `.library > main` as the shell draws the page
 * area.
 */
async function drawn(
  tiles: library.Tile[],
  prefs: Partial<BrowsePrefs> = {},
  who: Me = READER,
): Promise<HTMLElement> {
  let host!: HTMLElement
  await act(async () => {
    host = mount(
      <GateContext value={{ who, signOut: () => undefined }}>
        <BrowsePrefsContext value={{ ...browseModule.defaults, ...prefs }}>
          <MemoryRouter>
            <div className="library">
              <main>
                <GridWithPanel tiles={tiles} />
              </main>
            </div>
          </MemoryRouter>
        </BrowsePrefsContext>
      </GateContext>,
    )
  })
  return host
}

const need = <T extends Element>(el: T | null | undefined, what: string) => {
  if (!el) throw new Error(`no ${what}`)
  return el
}

/** Each tile's title, in the order drawn. */
const titlesIn = (el: Element) =>
  [...el.querySelectorAll(':scope > li .title')].map((t) => t.textContent)

/** Each section drawn, by its accessible name, with the titles it holds. */
const sectionsIn = (host: HTMLElement) =>
  [...host.querySelectorAll('section')].map((section) => ({
    name: host.querySelector(
      `[id="${section.getAttribute('aria-labelledby')}"]`,
    )?.textContent,
    titles: titlesIn(need(section.querySelector(':scope > ul.grid'), 'list')),
  }))

const imageOf = (li: Element) =>
  need(li.querySelector<HTMLImageElement>('.cover-box img'), 'cover image')

describe('SeriesGrid, a book', () => {
  it('draws a book as its cover and title, saying Book, its link opening the reader', async () => {
    const w = book({
      editions: [edition('a-lamp-alone', 'en', { book: true })],
      opens: 'en',
    })
    const host = await drawn([bookTile(w)])
    const li = need(host.querySelector('ul.grid > li'), 'tile')
    expect({
      cover: imageOf(li).getAttribute('src'),
      title: li.querySelector('.title')?.textContent,
      meta: li.querySelector('.meta')?.textContent,
      link: li.querySelector('a:not(.get)')?.getAttribute('href'),
    }).toEqual({
      cover: library.coverSources(coverOf('a-lamp-alone', 'en')).src,
      title: 'A Lamp Alone',
      meta: 'Book',
      link: library.readerPath(w),
    })
  })

  it('says how many editions a book has where it has more than one', async () => {
    const host = await drawn([
      bookTile(
        book({
          editions: [
            edition('a-lamp-alone', 'raw'),
            edition('a-lamp-alone', 'en'),
          ],
        }),
      ),
    ])
    expect(host.querySelector('ul.grid > li .meta')?.textContent).toBe(
      '2 editions',
    )
  })

  it('draws the cover of the edition the reader opens', async () => {
    const host = await drawn([
      bookTile(
        book({
          editions: [
            edition('a-lamp-alone', 'a'),
            edition('a-lamp-alone', 'b'),
          ],
          opens: 'b',
        }),
      ),
    ])
    expect(
      imageOf(need(host.querySelector('ul.grid > li'), 'tile')).getAttribute(
        'src',
      ),
    ).toBe(library.coverSources(coverOf('a-lamp-alone', 'b')).src)
  })

  it('draws a series as a stack and a book as one cover', async () => {
    const host = await drawn([seriesTile(series()), bookTile(book())])
    expect(
      [...host.querySelectorAll('ul.grid > li .cover-box')].map((box) =>
        box.classList.contains('cover-stack'),
      ),
    ).toEqual([true, false])
  })

  /**
   * O62's guard on a book as on a volume: no link that fails at the first
   * page, and the cover, the name, the line under it and the panel kept.
   */
  it('an unreadable book keeps its cover, its words and its i, and no link', async () => {
    const host = await drawn([
      bookTile(
        book({ editions: [edition('a-lamp-alone', 'raw', { missing: 1 })] }),
      ),
    ])
    const li = need(host.querySelector('ul.grid > li'), 'tile')
    expect(li.querySelector('a:not(.get)')).toBeNull()
    expect(li.querySelector('.unreadable')?.textContent).toBe(
      'files missing — cannot be opened',
    )
    expect(imageOf(li).getAttribute('src')).toBe(
      library.coverSources(coverOf('a-lamp-alone', 'raw')).src,
    )
    expect(li.querySelector('.panel-open')?.getAttribute('aria-label')).toBe(
      'details for A Lamp Alone',
    )
    expect(li.querySelector('.meta')?.textContent).toBe('Book')
  })
})

/**
 * The marks on `li`'s cover, in the order drawn: ⇄ by its words, the
 * editions mark by its title, whether it holds the icon, and the count it
 * shows.
 */
const marksOn = (li: Element) =>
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
        },
  )

/** The marks on each tile's cover, the tiles named by title. */
const marksOf = (host: HTMLElement, titles: string[]) =>
  titles.map((title) =>
    marksOn(
      need(
        [...host.querySelectorAll('ul.grid > li')].find(
          (li) => li.querySelector('.title')?.textContent === title,
        ),
        `${title}'s tile`,
      ),
    ),
  )

/**
 * One place on a cover for two marks that never show together: ⇄, where an
 * alignment joins two editions and so says there are several, and the
 * editions mark otherwise.
 */
describe('SeriesGrid, the marks on a cover', () => {
  it('marks a book ⇄ where it is aligned, else with the editions icon alone where it has several editions, readable or not', async () => {
    const host = await drawn([
      bookTile(
        book({
          slug: 'aligned-lamp',
          title: 'Aligned Lamp',
          aligned: true,
          editions: [
            edition('aligned-lamp', 'raw'),
            edition('aligned-lamp', 'en'),
          ],
        }),
      ),
      bookTile(
        book({
          slug: 'two-lamps',
          title: 'Two Lamps',
          editions: [edition('two-lamps', 'raw'), edition('two-lamps', 'en')],
        }),
      ),
      bookTile(book({ slug: 'one-lamp', title: 'One Lamp' })),
      bookTile(
        book({
          slug: 'lost-lamps',
          title: 'Lost Lamps',
          editions: [
            edition('lost-lamps', 'raw', { missing: 1 }),
            edition('lost-lamps', 'en'),
            edition('lost-lamps', 'fr'),
          ],
        }),
      ),
    ])
    // The fixture tells: the last book draws no link.
    expect(
      [...host.querySelectorAll('ul.grid > li .tile-unreadable .title')].map(
        (t) => t.textContent,
      ),
    ).toEqual(['Lost Lamps'])
    // Its line says how many, so a book's mark is the icon alone.
    expect(
      marksOf(host, ['Aligned Lamp', 'Two Lamps', 'One Lamp', 'Lost Lamps']),
    ).toEqual([
      [{ aligned: '⇄' }],
      [{ editions: '2 editions', icon: true, count: '' }],
      [],
      [{ editions: '3 editions', icon: true, count: '' }],
    ])
  })

  it('marks a series ⇄ and its count where a work is aligned, else with the editions icon alone where it has more editions than works', async () => {
    const host = await drawn([
      seriesTile(
        series({ id: 1, title: 'Aligned Series', aligned: 2, editions: 6 }),
      ),
      seriesTile(series({ id: 2, title: 'Editions Series', editions: 5 })),
      seriesTile(series({ id: 3, title: 'Plain Series' })),
    ])
    expect(
      marksOf(host, ['Aligned Series', 'Editions Series', 'Plain Series']),
    ).toEqual([
      [{ aligned: '⇄ 2' }],
      [{ editions: 'has works in several editions', icon: true, count: '' }],
      [],
    ])
  })
})

/** A tile's reading-progress lines, as its cover box holds them. */
const linesIn = (li: Element) =>
  [...li.querySelectorAll<HTMLElement>('.cover-box > .read-line')].map(
    (line) => ({
      role: line.getAttribute('role'),
      label: line.getAttribute('aria-label'),
      read: line.getAttribute('data-read'),
      // The server's content security policy drops a style attribute from
      // the first page.
      styled: line.hasAttribute('style'),
    }),
  )

describe('SeriesGrid, reading progress (O132)', () => {
  it.each([true, false])(
    'draws a part-read book’s line, an image saying how far, only with Reading progress on (%s), and none on an unread one or one with no place',
    async (readingProgress) => {
      const host = await drawn(
        [
          bookTile(
            book({
              unread: false,
              editions: [edition('a-lamp-alone', 'raw', { book: true })],
              place: { page: 25, percent: 62 },
            }),
          ),
          bookTile(book({ id: 2, slug: 'unopened', title: 'Unopened' })),
          // Part-read with no place, as a book counted before its offsets
          // were kept is.
          bookTile(
            book({
              id: 3,
              slug: 'placeless',
              title: 'Placeless',
              unread: false,
              editions: [edition('placeless', 'raw', { book: true })],
            }),
          ),
        ],
        { readingProgress },
      )
      expect([...host.querySelectorAll('ul.grid > li')].map(linesIn)).toEqual([
        readingProgress
          ? [{ role: 'img', label: '62% read', read: '62', styled: false }]
          : [],
        [],
        [],
      ])
    },
  )

  it.each([
    [true, ['5 volumes · 2 read', '5 volumes']],
    [false, ['5 volumes', '5 volumes']],
  ])(
    'counts a series’ read volumes only with Reading progress on (%s), and draws no line on a series',
    async (readingProgress, metas) => {
      const host = await drawn(
        [
          seriesTile(series({ works: 5, finished: 2 })),
          seriesTile(series({ id: 2, title: 'Unstarted', works: 5 })),
        ],
        { readingProgress },
      )
      expect({
        metas: [...host.querySelectorAll('ul.grid > li .meta')].map(
          (meta) => meta.textContent,
        ),
        lines: host.querySelectorAll('.read-line').length,
      }).toEqual({ metas, lines: 0 })
    },
  )
})

describe('SeriesGrid, together and apart', () => {
  const tiles = [
    bookTile(book({ slug: 'winter-lamp', title: 'Winter Lamp' })),
    seriesTile(series({ title: 'Middle Series' })),
    bookTile(book({ slug: 'autumn-lamp', title: 'Autumn Lamp' })),
  ]

  it('draws series and books in one list in the order given, together', async () => {
    const host = await drawn(tiles)
    const lists = [...host.querySelectorAll('ul.grid')]
    expect({
      lists: lists.length,
      titles: lists.map(titlesIn),
      headings: host.querySelectorAll('h2').length,
    }).toEqual({
      lists: 1,
      titles: [['Winter Lamp', 'Middle Series', 'Autumn Lamp']],
      headings: 0,
    })
  })

  it('draws Series then Books, each in the order given, apart', async () => {
    const host = await drawn(tiles, { seriesAndBooks: 'apart' })
    expect(sectionsIn(host)).toEqual([
      { name: 'Series', titles: ['Middle Series'] },
      { name: 'Books', titles: ['Winter Lamp', 'Autumn Lamp'] },
    ])
  })

  it('uses the drawn order across sections for a Shift-click after keyboard toggles', async () => {
    const mixed = [
      tiles[0],
      tiles[1],
      bookTile(book({ id: 2, title: 'Autumn Lamp', slug: 'autumn-lamp' })),
    ]
    function Grid() {
      const state = useGridPanel({
        tiles: mixed,
        library: undefined,
      })
      const selection = useCoverSelection('grid', undefined)
      return <SeriesGrid tiles={mixed} state={state} selection={selection} />
    }
    const host = mount(
      <BrowsePrefsContext
        value={{
          ...browseModule.defaults,
          seriesAndBooks: 'apart',
          panel: 'on-select',
        }}
      >
        <MemoryRouter>
          <Grid />
        </MemoryRouter>
      </BrowsePrefsContext>,
    )
    const dot = need(
      host.querySelector<HTMLButtonElement>(
        'button[aria-label="Select Middle Series"]',
      ),
      'series dot',
    )
    const firstChild = dot.closest('li')?.firstElementChild
    expect(dot.closest('a')).toBeNull()
    await flush(() => dot.click())
    const toggles = [
      ...host.querySelectorAll<HTMLButtonElement>('button[aria-pressed]'),
    ]
    expect(toggles.map((b) => b.getAttribute('aria-label'))).toEqual([
      'Middle Series',
      'Winter Lamp',
      'Autumn Lamp',
    ])
    expect(toggles[0].closest('li')?.firstElementChild).toBe(firstChild)
    // jsdom dispatches the key but does not synthesize a native button's click.
    for (const key of [' ', 'Enter']) {
      const before = toggles[0].getAttribute('aria-pressed')
      await flush(() => {
        toggles[0].focus()
        const native = toggles[0].dispatchEvent(
          new KeyboardEvent('keydown', {
            key,
            bubbles: true,
            cancelable: true,
          }),
        )
        if (native) toggles[0].click()
      })
      expect(toggles[0].getAttribute('aria-pressed')).not.toBe(before)
    }
    await flush(() => {
      toggles[2].dispatchEvent(
        new MouseEvent('click', {
          shiftKey: true,
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(toggles.map((b) => b.getAttribute('aria-pressed'))).toEqual([
      'true',
      'true',
      'true',
    ])
    expect(host.querySelector('a, .tile-panel, .panel-open')).toBeNull()
  })

  /**
   * `library.css` reveals the marks in both lists at once inside the box
   * apart draws them in, and holds them shown under `data-aligned`; the
   * browser project measures that, and this project, which CI runs, holds
   * the markup it keys on.
   */
  it('draws apart’s two sections in one box, and none together', async () => {
    const [together, apart] = [
      await drawn(tiles),
      await drawn(tiles, { seriesAndBooks: 'apart' }),
    ]
    expect(
      [together, apart].map((host) =>
        [...host.querySelectorAll('section')].map(
          (section) => section.parentElement?.className,
        ),
      ),
    ).toEqual([[], ['grid-apart', 'grid-apart']])
    expect(together.querySelector('.grid-apart')).toBeNull()
  })

  it('marks every list to keep the marks shown while Always show aligned is on, and only then, together and apart', async () => {
    const lists = async (prefs: Partial<BrowsePrefs>) =>
      [...(await drawn(tiles, prefs)).querySelectorAll('ul.grid')].map((ul) =>
        ul.getAttribute('data-aligned'),
      )
    expect([
      await lists({ alwaysShowAligned: true }),
      await lists({ alwaysShowAligned: true, seriesAndBooks: 'apart' }),
      await lists({ alwaysShowAligned: false }),
      await lists({ alwaysShowAligned: false, seriesAndBooks: 'apart' }),
    ]).toEqual([['always'], ['always', 'always'], [null], [null, null]])
  })

  it('draws no section for a kind with no tile, apart', async () => {
    const host = await drawn([tiles[0], tiles[2]], { seriesAndBooks: 'apart' })
    expect({
      sections: sectionsIn(host),
      headings: [...host.querySelectorAll('h2')].map((h) => h.textContent),
    }).toEqual({
      sections: [{ name: 'Books', titles: ['Winter Lamp', 'Autumn Lamp'] }],
      headings: ['Books'],
    })
  })

  /**
   * The first screen's covers load at once wherever they are drawn: the
   * count runs on from the Series section into the Books one.
   */
  it('loads covers at once by the order drawn, across both sections, apart', async () => {
    const { grid } = library.firstScreenCovers(
      coverSizeOf(browseModule.defaults),
      window.innerWidth,
      window.innerHeight,
    )
    const loading = async (count: number) => {
      const host = await drawn(
        [
          ...Array.from({ length: count }, (_, i) =>
            seriesTile(series({ id: i + 1, title: `Series ${i + 1}` })),
          ),
          bookTile(book()),
        ],
        { seriesAndBooks: 'apart' },
      )
      const books = need(host.querySelectorAll('section')[1], 'Books section')
      return imageOf(need(books.querySelector('li'), 'book')).getAttribute(
        'loading',
      )
    }
    expect(await loading(grid)).toBe('lazy')
    expect(await loading(1)).toBe('eager')
  })
})

describe('SeriesGrid, a book’s panel', () => {
  const two = [
    bookTile(book({ slug: 'winter-lamp', title: 'Winter Lamp' })),
    seriesTile(series()),
    bookTile(book({ slug: 'autumn-lamp', title: 'Autumn Lamp' })),
  ]
  const tileOf = (host: HTMLElement, slug: string) =>
    need(
      [...host.querySelectorAll('ul.grid > li')].find(
        (li) => li.querySelector(`a[href$="/${slug}"]`) !== null,
      ),
      `${slug}'s tile`,
    )
  /** Which tile each drawn panel is in, by its title. */
  const panelsIn = (host: HTMLElement) =>
    [...host.querySelectorAll('.tile-panel')].map(
      (panel) =>
        panel.parentElement?.matches('ul.grid > li') &&
        panel.parentElement.querySelector('.title')?.textContent,
    )
  const iOf = (tile: Element) =>
    need(
      tile.querySelector<HTMLButtonElement>(
        ':scope > .tile-body > .panel-open',
      ),
      'i',
    )
  /** `slug`'s tile, its panel opened by its `i` and its work read. */
  async function openBook(host: HTMLElement, slug: string) {
    const tile = tileOf(host, slug)
    await flush(() => {
      iOf(tile).click()
    })
    await land()
    return tile
  }

  it('opens a book’s panel on its i, inside its tile, from one read of its work', async () => {
    const host = await drawn(two, { panel: 'button' })
    const i = need(
      tileOf(host, 'autumn-lamp').querySelector<HTMLButtonElement>(
        '.panel-open',
      ),
      'i',
    )
    await flush(() => {
      i.click()
    })
    await land()
    expect(panelsIn(host)).toEqual(['Autumn Lamp'])
    // Closed and opened again: the read is kept.
    await flush(() => {
      i.click()
    })
    await flush(() => {
      i.click()
    })
    await land()
    expect({
      panels: panelsIn(host),
      reads: vi.mocked(library.work).mock.calls,
    }).toEqual({ panels: ['Autumn Lamp'], reads: [['autumn-lamp']] })
  })

  it('opens a book’s panel on select, for focus and for the pointer, and draws no i', async () => {
    const host = await drawn(two, { panel: 'on-select' })
    expect(host.querySelectorAll('.panel-open')).toHaveLength(0)
    await flush(() => {
      tileOf(host, 'winter-lamp')
        .querySelector('a')
        ?.dispatchEvent(new FocusEvent('focusin', { bubbles: true }))
    })
    await land()
    expect(panelsIn(host)).toEqual(['Winter Lamp'])
    await flush(() => {
      tileOf(host, 'autumn-lamp')
        .querySelector('a')
        ?.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }))
    })
    await land()
    expect(panelsIn(host)).toEqual(['Autumn Lamp'])
  })

  it('closes a book’s panel on Escape and sends focus back to its i', async () => {
    const host = await drawn(two, { panel: 'button' })
    const tile = await openBook(host, 'autumn-lamp')
    const download = need(
      tile.querySelector<HTMLAnchorElement>('.tile-panel a.get'),
      '↓ Download',
    )
    await flush(() => {
      download.focus()
    })
    await flush(() => {
      download.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(panelsIn(host)).toEqual([])
    expect(document.activeElement).toBe(iOf(tile))
  })

  /** A work in no series is a book; `Series.test.tsx` holds a volume's words. */
  it('says a book with one edition has nothing to pair, calling it a book', async () => {
    const host = await drawn(two, { panel: 'button' })
    const tile = await openBook(host, 'autumn-lamp')
    expect(
      tile.querySelector('.tile-panel .alignment-panel')?.textContent,
    ).toBe('This book has one edition, so there is nothing to pair it with.')
  })

  it('shows admins "Chapters & copies →" linking to /works/:slug in a book’s panel when curation is true, with no inline copy or split controls', async () => {
    vi.mocked(library.work).mockImplementation(async (slug) => ({
      ...book({
        slug,
        editions: [edition(slug, 'raw'), edition(slug, 'en')],
      }),
      series: null,
      alignments: [],
      curation: true,
    }))
    const host = await drawn(two, { panel: 'button' }, ADMIN)
    const tile = await openBook(host, 'autumn-lamp')
    const link = need(
      tile.querySelector<HTMLAnchorElement>('.tile-panel a.curation-link'),
      'Chapters & copies link',
    )
    expect(link.textContent).toBe('Chapters & copies →')
    expect(link.getAttribute('href')).toBe('/works/autumn-lamp')
    expect(tile.querySelector('.tile-panel .match-marks')).toBeNull()
    expect(tile.querySelector('.tile-panel fieldset.copies')).toBeNull()
    expect(tile.querySelector('.tile-panel input[type="radio"]')).toBeNull()
    expect(tile.querySelector('.tile-panel button[name="split"]')).toBeNull()
    expect(
      tile.querySelector('.tile-panel button[name="undo-split"]'),
    ).toBeNull()
  })

  it('hides the curation link from readers and when curation is omitted', async () => {
    vi.mocked(library.work).mockImplementation(async (slug) => ({
      ...book({ slug }),
      series: null,
      alignments: [],
      curation: true,
    }))
    const readerHost = await drawn(two, { panel: 'button' }, READER)
    const readerTile = await openBook(readerHost, 'autumn-lamp')
    expect(readerTile.querySelector('.tile-panel a.curation-link')).toBeNull()
    expect(readerTile.querySelector('.tile-panel .edition-group')).toBeNull()

    vi.mocked(library.work).mockImplementation(async (slug) => ({
      ...book({ slug }),
      series: null,
      alignments: [],
    }))
    const adminHost = await drawn(two, { panel: 'button' }, ADMIN)
    const adminTile = await openBook(adminHost, 'autumn-lamp')
    expect(adminTile.querySelector('.tile-panel a.curation-link')).toBeNull()
    expect(adminTile.querySelector('.tile-panel .edition-group')).not.toBeNull()
  })

  it('draws no i and opens no panel with the panel off', async () => {
    const host = await drawn(two, { panel: 'off' })
    expect({
      i: host.querySelectorAll('.panel-open').length,
      download: [...host.querySelectorAll('ul.grid > li a.get')].map((a) =>
        a.getAttribute('aria-label'),
      ),
    }).toEqual({
      i: 0,
      download: ['download Winter Lamp — raw', 'download Autumn Lamp — raw'],
    })
    for (const slug of ['winter-lamp', 'autumn-lamp']) {
      const link = need(tileOf(host, slug).querySelector('a'), 'link')
      await flush(() => {
        link.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }))
        link.dispatchEvent(new FocusEvent('focusin', { bubbles: true }))
      })
    }
    await land()
    expect(host.querySelectorAll('.tile-panel')).toHaveLength(0)
    expect(vi.mocked(library.work)).not.toHaveBeenCalled()
  })
})

describe('SeriesGrid and VolumeTile, missing-cover author wiring', () => {
  it('passes s.author to <Cover /> for coverless series tiles and omits it when absent', async () => {
    const host = await drawn([
      seriesTile(
        series({
          id: 1,
          title: 'In Search of Lost Time',
          cover: null,
          author: 'Marcel Proust',
        }),
      ),
      seriesTile(
        series({
          id: 2,
          title: 'Untitled Series',
          cover: null,
        }),
      ),
    ])
    const tiles = [...host.querySelectorAll('ul.grid > li')]
    expect(
      tiles.map((li) => ({
        title: li.querySelector('.cover-missing-title')?.textContent ?? null,
        author: li.querySelector('.cover-missing-author')?.textContent ?? null,
      })),
    ).toEqual([
      { title: 'In Search of Lost Time', author: 'Marcel Proust' },
      { title: 'Untitled Series', author: null },
    ])
  })

  it('passes edition author or falls back to work author for coverless book tiles', async () => {
    const host = await drawn([
      bookTile(
        book({
          slug: 'edition-author',
          title: 'Edition Author Book',
          author: 'Work Fallback',
          opens: 'en',
          editions: [
            edition('edition-author', 'raw', {
              cover: null,
              author: 'Raw Author',
            }),
            edition('edition-author', 'en', {
              cover: null,
              author: 'English Translator',
            }),
          ],
        }),
      ),
      bookTile(
        book({
          slug: 'work-author',
          title: 'Work Author Book',
          author: 'Primary Author',
          editions: [edition('work-author', 'raw', { cover: null })],
        }),
      ),
      bookTile(
        book({
          slug: 'no-author',
          title: 'No Author Book',
          editions: [edition('no-author', 'raw', { cover: null })],
        }),
      ),
    ])
    const tiles = [...host.querySelectorAll('ul.grid > li')]
    expect(
      tiles.map((li) => ({
        title: li.querySelector('.cover-missing-title')?.textContent ?? null,
        author: li.querySelector('.cover-missing-author')?.textContent ?? null,
      })),
    ).toEqual([
      { title: 'Edition Author Book', author: 'English Translator' },
      { title: 'Work Author Book', author: 'Primary Author' },
      { title: 'No Author Book', author: null },
    ])
  })

  it('VolumeTile forwards shown edition or leading edition/work author for coverless volumes', async () => {
    const w = book({
      slug: 'volume-author',
      title: 'Volume One',
      author: 'Series Author',
      editions: [
        edition('volume-author', 'raw', { cover: null, author: 'Lead Author' }),
        edition('volume-author', 'en', { cover: null }),
      ],
    })
    function Volumes() {
      const state = useGridPanel({
        tiles: [],
        library: undefined,
      })
      return (
        <ul className="volumes">
          <VolumeTile w={w} shown={w.editions[1]} eager={false} state={state} />
          <VolumeTile w={w} shown={undefined} eager={false} state={state} />
        </ul>
      )
    }
    let host!: HTMLElement
    await act(async () => {
      host = mount(
        <GateContext value={{ who: READER, signOut: () => undefined }}>
          <BrowsePrefsContext value={browseModule.defaults}>
            <MemoryRouter>
              <Volumes />
            </MemoryRouter>
          </BrowsePrefsContext>
        </GateContext>,
      )
    })
    const tiles = [...host.querySelectorAll('ul.volumes > li')]
    expect(
      tiles.map((li) => ({
        title: li.querySelector('.cover-missing-title')?.textContent ?? null,
        author: li.querySelector('.cover-missing-author')?.textContent ?? null,
      })),
    ).toEqual([
      { title: 'Volume One', author: 'Series Author' },
      { title: 'Volume One', author: 'Lead Author' },
    ])
  })
})
