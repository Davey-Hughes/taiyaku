import { act } from 'react'
import { MemoryRouter, Route, Routes } from 'react-router'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import * as backupApi from '../src/backup'
import { Config } from '../src/Config.tsx'
import { invalidateLibraryViews } from '../src/pageReads'
import { SplitEditions } from '../src/SplitEditions.tsx'
import * as splitApi from '../src/splitEditions'
import { deferred, flush, land } from './support/async'
import { press } from './support/input'
import { mount } from './support/mount'

vi.mock('../src/splitEditions', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/splitEditions')>()),
  listSplitEditions: vi.fn(),
}))
vi.mock('../src/backup', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/backup')>()),
  listBackups: vi.fn(),
}))

/**
 * Two editions as the route sends them, by title. Foo's Kids corner holds
 * its middle file and Manga the other two, so a line that swapped a count
 * for its total, or a link that took the other library's name, reads
 * differently. Bar's Shared holds both its files, Bar 01 under a directory
 * of each library.
 */
const TWO: splitApi.SplitEdition[] = [
  {
    work: 'bar',
    title: 'Bar',
    edition: 'en',
    pages: 10,
    members: [
      {
        path: '/s/Series/Sub/Bar 01.cbz',
        root: 7,
        pages: 4,
        directories: [
          { root: 3, path: '/m', libraries: [1] },
          { root: 7, path: '/s', libraries: [3] },
        ],
      },
      {
        path: 'Bar 02.cbz',
        root: 7,
        pages: 6,
        directories: [{ root: 7, path: '/s', libraries: [3] }],
      },
    ],
    libraries: [
      { id: 1, name: 'Manga', members: 1, pages: 4 },
      { id: 3, name: 'Shared', members: 2, pages: 10 },
    ],
  },
  {
    work: 'foo',
    title: 'Foo',
    edition: 'raw',
    pages: 9,
    members: [
      {
        path: 'Foo v01 part1.cbz',
        root: 3,
        pages: 1,
        directories: [{ root: 3, path: '/m', libraries: [1] }],
      },
      {
        path: 'Foo v01 part2.cbz',
        root: 5,
        pages: 3,
        directories: [{ root: 5, path: '/k', libraries: [2] }],
      },
      {
        path: 'Foo v01 part3.cbz',
        root: 3,
        pages: 5,
        directories: [{ root: 3, path: '/m', libraries: [1] }],
      },
    ],
    libraries: [
      { id: 2, name: 'Kids corner', members: 1, pages: 3 },
      { id: 1, name: 'Manga', members: 2, pages: 6 },
    ],
  },
]

async function settle() {
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(
      <MemoryRouter>
        <SplitEditions />
      </MemoryRouter>,
    )
    await Promise.resolve()
    await Promise.resolve()
  })
  if (!host) throw new Error('nothing mounted')
  await flush()
  return host
}

/** The editions listed, one row group each. */
const listed = (host: HTMLElement) => [
  ...host.querySelectorAll<HTMLTableSectionElement>(
    '.split-editions table > tbody',
  ),
]

/** One edition as a person reads it: its heading, coverage and file rows. */
const read = (group: HTMLTableSectionElement) => {
  const [heading, ...files] = group.rows
  const header = heading.cells[0]
  return {
    title: header.querySelector('h3')?.textContent,
    sees: [...header.querySelectorAll('li')].map((line) => line.textContent),
    files: files.map(({ cells: [file, pages, directories] }) => ({
      file: file.textContent,
      pages: pages.textContent,
      dirs: [...directories.querySelectorAll('a')].map((a) => [
        a.textContent,
        a.getAttribute('href'),
      ]),
    })),
  }
}

beforeEach(() => {
  vi.clearAllMocks()
  vi.mocked(splitApi.listSplitEditions).mockResolvedValue({ editions: [] })
  vi.mocked(backupApi.listBackups).mockResolvedValue({ backups: [] })
})

describe('SplitEditions', () => {
  it('heads itself Split editions, with what a split is as its line', async () => {
    const host = await settle()
    const header = host.querySelector(
      '.split-editions > .page-header',
    ) as HTMLElement
    expect(header.querySelector('.page-title')?.tagName).toBe('H2')
    expect(header.querySelector('.page-title')?.textContent).toBe(
      'Split editions',
    )
    expect(header.querySelector('.page-description')?.textContent).toBe(
      'An edition is split when a library shows some of its files and not all of them. An account granted only some of those libraries sees only their files, with the pages renumbered. An account granted every library listed sees every file a directory holds, and an account that sees every library, as an administrator does, sees the whole edition.',
    )
  })

  it('lists each edition with a line per library, in the order sent, and says every file where a library holds them all', async () => {
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({ editions: TWO })
    const host = await settle()
    const tables = host.querySelectorAll('.split-editions table')
    expect(tables).toHaveLength(1)
    expect(
      [...tables[0].querySelectorAll('thead th[scope="col"]')].map(
        (th) => th.textContent,
      ),
    ).toEqual(['File', 'Pages', 'Directories'])
    const groups = listed(host)
    for (const group of groups) {
      expect(group.rows[0].cells).toHaveLength(1)
      const header = group.rows[0].cells[0]
      expect(header.matches('th[scope="rowgroup"]')).toBe(true)
      expect(header.colSpan).toBe(3)
    }
    const rows = groups.map(read)
    expect(rows.map(({ title, sees }) => ({ title, sees }))).toEqual([
      {
        title: 'Bar\u00a0·\u00a0en',
        sees: [
          'Manga sees 1 of 2 files, 4 of 10 pages',
          'Shared sees every file',
        ],
      },
      {
        title: 'Foo\u00a0·\u00a0raw',
        sees: [
          'Kids corner sees 1 of 3 files, 3 of 9 pages',
          'Manga sees 2 of 3 files, 6 of 9 pages',
        ],
      },
    ])
  })

  it('keeps different editions of the same work in separate groups in the order sent', async () => {
    const [bar] = TWO
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({
      editions: [
        { ...bar, edition: 'raw', members: bar.members.slice(1) },
        { ...bar, members: bar.members.slice(0, 1) },
      ],
    })
    const host = await settle()
    expect(
      listed(host)
        .map(read)
        .map(({ title, files }) => [title, files.map(({ file }) => file)]),
    ).toEqual([
      ['Bar\u00a0·\u00a0raw', ['Bar 02.cbz']],
      ['Bar\u00a0·\u00a0en', ['Series/Sub/Bar 01.cbz']],
    ])
  })

  it('associates each file cell with its column and edition headers', async () => {
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({ editions: TWO })
    const host = await settle()
    const columns = [...host.querySelectorAll('.split-editions thead th')]
    const groups = listed(host)
    const headers = [...host.querySelectorAll('.split-editions th[id]')]
    expect(headers).toHaveLength(5)
    expect(new Set(headers.map(({ id }) => id)).size).toBe(5)
    for (const group of groups) {
      const [heading, ...files] = group.rows
      for (const file of files) {
        for (const [i, cell] of [...file.cells].entries()) {
          const ids = cell.headers.split(/\s+/)
          expect(
            ids.map((id) => headers.find((header) => header.id === id)),
          ).toEqual([columns[i], heading.cells[0]])
        }
      }
    }
  })

  it('lists each file with its pages, and links each directory holding it to that directory’s page in its own library', async () => {
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({ editions: TWO })
    const host = await settle()
    expect(listed(host).map((group) => read(group).files)).toEqual([
      [
        {
          file: 'Series/Sub/Bar 01.cbz',
          pages: '4 pages',
          dirs: [
            ['/m', '/config/libraries/Manga/dirs/3'],
            ['/s', '/config/libraries/Shared/dirs/7'],
          ],
        },
        {
          file: 'Bar 02.cbz',
          pages: '6 pages',
          dirs: [['/s', '/config/libraries/Shared/dirs/7']],
        },
      ],
      [
        {
          file: 'Foo v01 part1.cbz',
          pages: '1 page',
          dirs: [['/m', '/config/libraries/Manga/dirs/3']],
        },
        {
          file: 'Foo v01 part2.cbz',
          pages: '3 pages',
          dirs: [['/k', '/config/libraries/Kids%20corner/dirs/5']],
        },
        {
          file: 'Foo v01 part3.cbz',
          pages: '5 pages',
          dirs: [['/m', '/config/libraries/Manga/dirs/3']],
        },
      ],
    ])
  })

  it('uses the recorded owner when another directory contains the stored path', async () => {
    const [bar] = TWO
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({
      editions: [
        {
          ...bar,
          members: [
            {
              ...bar.members[0],
              directories: [
                { root: 3, path: '/s/Series', libraries: [1] },
                { root: 7, path: '/s', libraries: [3] },
              ],
            },
            bar.members[1],
          ],
        },
      ],
    })
    const host = await settle()
    expect(host.querySelector('tbody td.lead > code')?.textContent).toBe(
      'Series/Sub/Bar 01.cbz',
    )
  })

  it('keeps the stored path when it cannot be made relative', async () => {
    const [bar] = TWO
    const paths: [number | null | undefined, string, string?][] = [
      [null, '/media/volumes/no-owner.cbz'],
      [undefined, '/media/volumes/old-response.cbz'],
      [99, '/media/volumes/missing-owner.cbz'],
      [7, '/media/volumes-extra/book.cbz'],
      [7, '/media/volumes'],
      [7, '/media/volumes/../book.cbz'],
      [7, '/media/volumes/./book.cbz'],
      [7, '/media/volumes//book.cbz'],
      [7, '/media/volumes/book.cbz/'],
      [7, 'Series/book.cbz'],
      [7, 'media/volumes/Series/book.cbz', 'media/volumes'],
      [7, '/media//volumes/book.cbz', '/media//volumes'],
      [7, '/media/./volumes/book.cbz', '/media/./volumes'],
      [7, '/media/../volumes/book.cbz', '/media/../volumes'],
    ]
    const members = paths.map(([root, path, base = '/media/volumes']) => ({
      root,
      path,
      pages: 1,
      directories: [{ root: 7, path: base, libraries: [3] }],
    }))
    // The legacy JSON member has no root key.
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue(
      JSON.parse(JSON.stringify({ editions: [{ ...bar, members }] })),
    )
    const host = await settle()
    expect(
      [...host.querySelectorAll('tbody td.lead > code')].map(
        (code) => code.textContent,
      ),
    ).toEqual(paths.map(([, path]) => path))
  })

  it.each([
    ['/', '/Series/book.cbz'],
    ['/media/volumes/', '/media/volumes/Series/book.cbz'],
  ])('displays the file relative to %s', async (base, path) => {
    const [bar] = TWO
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({
      editions: [
        {
          ...bar,
          members: [
            {
              path,
              root: 7,
              pages: 1,
              directories: [{ root: 7, path: base, libraries: [3] }],
            },
          ],
        },
      ],
    })
    const host = await settle()
    expect(host.querySelector('tbody td.lead > code')?.textContent).toBe(
      'Series/book.cbz',
    )
  })

  it('draws a directory whose library the edition does not list as its path alone, with no link', async () => {
    const [bar] = TWO
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({
      editions: [{ ...bar, libraries: bar.libraries.slice(0, 1) }],
    })
    const host = await settle()
    const dirs = [
      ...listed(host)[0].querySelectorAll('.split-edition-dirs > li'),
    ].map((li) => [li.textContent, li.querySelector('a')?.getAttribute('href')])
    expect(dirs).toEqual([
      ['/m', '/config/libraries/Manga/dirs/3'],
      ['/s', undefined],
      ['/s', undefined],
    ])
  })

  it('links a directory several libraries hold once, under the first library the edition lists that holds it', async () => {
    const [bar] = TWO
    const held = (libraries: number[]) => ({
      ...bar,
      members: [
        {
          path: 'Bar 01.cbz',
          root: 3,
          pages: 4,
          directories: [{ root: 3, path: '/m', libraries }],
        },
      ],
    })
    const link = async (edition: splitApi.SplitEdition) => {
      vi.mocked(splitApi.listSplitEditions).mockResolvedValue({
        editions: [edition],
      })
      const host = await settle()
      return [
        ...listed(host)[0].querySelectorAll('.split-edition-dirs > li'),
      ].map((li) => [
        li.textContent,
        [...li.querySelectorAll('a')].map((a) => a.getAttribute('href')),
      ])
    }
    // Manga (1) and Shared (3) both listed: Manga's page.
    expect(await link(held([1, 3]))).toEqual([
      ['/m', ['/config/libraries/Manga/dirs/3']],
    ])
    // Kids corner (2) is not the edition's: Shared's page.
    expect(await link(held([2, 3]))).toEqual([
      ['/m', ['/config/libraries/Shared/dirs/3']],
    ])
    // The server sends an edition's libraries by name, so Anime (4) comes
    // before Manga (1) there: the edition's order, not the ids', picks
    // Anime (spec decision 29).
    expect(
      await link({
        ...held([1, 4]),
        libraries: [
          { id: 4, name: 'Anime', members: 1, pages: 4 },
          ...bar.libraries,
        ],
      }),
    ).toEqual([['/m', ['/config/libraries/Anime/dirs/3']]])
    // Neither Kids corner (2) nor library 5 is the edition's: its path
    // alone, with no link.
    expect(await link(held([2, 5]))).toEqual([['/m', []]])
  })

  it('says how to split one under the list, and draws no empty line beside it', async () => {
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({ editions: TWO })
    const host = await settle()
    const root = host.querySelector('.split-editions') as HTMLElement
    expect(root.querySelector('.empty')).toBeNull()
    const box = root.querySelector(
      ':scope > .settings-section > .settings-box',
    ) as HTMLElement
    expect([...box.children].map((child) => child.tagName)).toEqual(['TABLE'])
    const after = root.querySelector(':scope > .settings-section + p')
    expect(after?.className).toBe('split-edition-how')
    expect(after?.textContent).toBe(
      'To split one, give one of its directories its own edition key (in the directory’s settings, or with a rule), then scan that directory.',
    )
  })

  it('says no edition is split when there are none, and nothing else in the box or under it', async () => {
    const host = await settle()
    const root = host.querySelector('.split-editions') as HTMLElement
    const box = root.querySelector(
      ':scope > .settings-section > .settings-box',
    ) as HTMLElement
    expect([...box.children].map((child) => child.className)).toEqual(['empty'])
    expect(box.textContent).toBe('No edition is split between libraries.')
    expect(root.querySelector('table')).toBeNull()
    expect(root.querySelector('.split-edition-how')).toBeNull()
  })

  it('draws a refusal as the server’s sentence, and no body', async () => {
    vi.mocked(splitApi.listSplitEditions).mockRejectedValue(
      new Error(
        '/api/library/split-editions: 403 only an administrator may do this',
      ),
    )
    const host = await settle()
    await flush()
    const root = host.querySelector('.split-editions') as HTMLElement
    expect(
      [...root.querySelectorAll(':scope > [role="alert"]')].map(
        (p) => p.textContent,
      ),
    ).toEqual([
      '/api/library/split-editions: 403 only an administrator may do this',
    ])
    expect(root.querySelector(':scope > .settings-section')).toBeNull()
    expect(root.querySelector('.split-edition-how')).toBeNull()
  })
})

describe('Configuration’s Split editions tab', () => {
  async function at(entry: string) {
    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(
        <MemoryRouter initialEntries={[entry]}>
          <Routes>
            <Route path="/config/*" element={<Config />} />
          </Routes>
        </MemoryRouter>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    if (!host) throw new Error('nothing mounted')
    await flush()
    return host
  }

  const tab = (host: HTMLElement, label: string) => {
    const link = [...host.querySelectorAll('.config-nav a')].find(
      (a) => a.textContent === label,
    )
    if (link === undefined) throw new Error(`no tab ${label}`)
    return link
  }

  it('is the last tab, at /config/split-editions, and draws the screen there', async () => {
    const host = await at('/config/split-editions')
    const links = [...host.querySelectorAll('.config-nav a')]
    expect(
      [links.at(-1)].map((a) => [
        a?.textContent,
        a?.getAttribute('href'),
        a?.getAttribute('aria-current'),
      ]),
    ).toEqual([['Split editions', '/config/split-editions', 'page']])
    expect(
      host.querySelector('.config > .split-editions .page-title')?.textContent,
    ).toBe('Split editions')
  })

  it('asks the server again each time the tab is opened', async () => {
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({ editions: TWO })
    const host = await at('/config/split-editions')
    expect(splitApi.listSplitEditions).toHaveBeenCalledTimes(1)

    await press(tab(host, 'Backup'))
    expect(host.querySelector('.split-editions')).toBeNull()
    expect(host.querySelector('.config > .backup')).not.toBeNull()

    await press(tab(host, 'Split editions'))
    await flush()
    expect(host.querySelector('.split-editions')).not.toBeNull()
    expect(splitApi.listSplitEditions).toHaveBeenCalledTimes(2)
  })

  it('waits on a return after a scan for the new list, rather than drawing the one kept from before it', async () => {
    vi.mocked(splitApi.listSplitEditions).mockResolvedValue({ editions: TWO })
    const host = await at('/config/split-editions')
    expect(listed(host)).toHaveLength(2)
    await press(tab(host, 'Backup'))
    // What a scan's end does (`LibraryPage`, `RootRow`, `DirPage`).
    invalidateLibraryViews()
    const again = deferred<{ editions: splitApi.SplitEdition[] }>()
    vi.mocked(splitApi.listSplitEditions).mockReturnValue(again.promise)

    await press(tab(host, 'Split editions'))
    const root = host.querySelector('.config > .split-editions') as HTMLElement
    expect(root.querySelector(':scope > .settings-section')).toBeNull()
    expect(listed(host)).toHaveLength(0)

    again.resolve({ editions: TWO.slice(1) })
    await land()
    expect(listed(host).map((group) => read(group).title)).toEqual([
      'Foo\u00a0·\u00a0raw',
    ])
  })
})
