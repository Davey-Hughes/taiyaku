import { act, type ReactNode, useState } from 'react'
import { MemoryRouter, type NavigateFunction, useNavigate } from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import * as api from '../src/api'
import { GateContext } from '../src/gate'
import * as library from '../src/library'
import { ABOUT, LIBRARY_STATUS, seriesRead } from '../src/pageReads'
import { entryOf, heldCounts, IDLE_KEPT, read, readSet } from '../src/reads'
import { AppRoutes } from '../src/Routes'
import * as workCurationApi from '../src/workCuration'
import { deferred, flush, land } from './support/async'
import { mount } from './support/mount'
import { fakeStorage } from './support/storage'
import { landRouteChunks } from './support/routeChunks'
import { serveFeed } from './support/scanFeed'
import { topLevel } from './support/arrangement'

await landRouteChunks()

/**
 * The page under a reader, through `AppRoutes` under `MemoryRouter`. Both
 * readers are a stand-in that reports what a reader reports only when one of
 * its buttons is pressed, and names its tab as a reader does.
 */

interface StandIn {
  onLeave: () => void
  onSeries?: (series: { id: number; title: string } | null) => void
  onDrawn?: () => void
}

const { standIn } = vi.hoisted(() => ({
  standIn: (useDocumentTitle: (name: string) => void) =>
    function Reader({ onLeave, onSeries, onDrawn }: StandIn) {
      useDocumentTitle('Reader')
      return (
        <div data-testid="reader">
          <button type="button" onClick={onLeave}>
            leave
          </button>
          <button
            type="button"
            onClick={() => onSeries?.({ id: 7, title: 'Seven' })}
          >
            in series 7
          </button>
          <button
            type="button"
            onClick={() => onSeries?.({ id: 8, title: 'Eight' })}
          >
            in series 8
          </button>
          <button type="button" onClick={() => onDrawn?.()}>
            drawn
          </button>
        </div>
      )
    },
}))

vi.mock('../src/App', async () => ({
  default: standIn((await import('../src/title')).useDocumentTitle),
}))
vi.mock('../src/BookReader', async () => ({
  BookReader: standIn((await import('../src/title')).useDocumentTitle),
}))
vi.mock('../src/about', async (importOriginal) => {
  const { ABOUT } = await import('./support/about')
  return {
    ...(await importOriginal<typeof import('../src/about')>()),
    about: vi.fn().mockResolvedValue(ABOUT),
  }
})
vi.mock('../src/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/api')>()),
  progressSavedWithin: vi.fn(),
}))
vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  search: vi.fn(),
  oneSeries: vi.fn(),
  work: vi.fn(),
}))
// The View panel's reading direction is read by itself, beside the page's reads.
vi.mock('../src/readingDirection', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/readingDirection')>()),
  readingDirections: vi.fn(async () => ({ user_id: 1, entries: [] })),
}))
vi.mock('../src/workCuration', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/workCuration')>()),
  fetchWorkCuration: vi.fn(),
}))

const thumb = (n: number) => `/api/works/v${n}/raw/pages/0/thumb?v=${n}`

/** Volume `n`, read in the book reader where `book` says so. */
const volume = (n: number, book = false): library.WorkCard => ({
  id: n,
  slug: `v${n}`,
  title: `Volume ${n}`,
  volume: n,
  aligned: false,
  pages: 180,
  editions: [
    {
      key: 'raw',
      label: 'Raw',
      members: 1,
      pages: 180,
      missing: 0,
      cover: thumb(n),
      ...(book && { book: true }),
    },
  ],
  opens: 'raw',
  unread: true,
})

const card = (id: number, title: string): library.SeriesCard => ({
  id,
  title,
  works: 3,
  editions: 1,
  aligned: 0,
  added: id,
  unread: 3,
  cover: thumb(id),
})

/** Series 7, "Seven": volumes 1 and 3 comics, 2 a book. */
const SEVEN = {
  series: { ...card(7, 'Seven'), titles: [] },
  works: [volume(1), volume(2, true), volume(3)],
}

const EIGHT = {
  series: { ...card(8, 'Eight'), titles: [] },
  works: [volume(4), volume(5)],
}

/** The Library view's "Back from reading" (O431), stored where the shell keeps it. */
const storeBackFromReading = (value: string) =>
  localStorage.setItem(
    'taiyaku.prefs.browse',
    JSON.stringify({ backFromReading: value }),
  )

/** The browse `panel` preference, stored where the shell keeps it. */
const storePanel = (value: string) =>
  localStorage.setItem('taiyaku.prefs.browse', JSON.stringify({ panel: value }))

let navigate: NavigateFunction | undefined

/** `routes` at `path`, beside a probe that steps through the history, with the reads landed. */
async function at(
  path: string,
  routes: ReactNode = <AppRoutes />,
): Promise<HTMLElement> {
  // Declared here: `useComponentExportOnlyModules` refuses one at module scope.
  function Nav() {
    navigate = useNavigate()
    return null
  }
  const host = mount(
    <MemoryRouter initialEntries={[path]}>
      {routes}
      <Nav />
    </MemoryRouter>,
  )
  await land()
  return host
}

/** The browser's Back. */
async function back() {
  await act(async () => {
    await navigate?.(-1)
  })
  await land()
}

function need<T extends Element = HTMLElement>(
  host: ParentNode,
  selector: string,
): T {
  const found = host.querySelector<T>(selector)
  if (!found) throw new Error(`no ${selector}`)
  return found
}

/** Clicks the link to `path` within `within`, a selector, as a reader is opened. */
async function open(host: HTMLElement, within: string, path: string) {
  const link = need<HTMLAnchorElement>(host, `${within} a[href="${path}"]`)
  await flush(() => link.click())
  await land()
}

/** Presses the reader's button named `name`. */
async function press(host: HTMLElement, name: string) {
  const button = [
    ...host.querySelectorAll<HTMLButtonElement>(
      '[data-testid="reader"] button',
    ),
  ].find((b) => b.textContent === name)
  if (!button) throw new Error(`no ${name} button in the reader`)
  await flush(() => button.click())
  await land()
}

const images = (host: ParentNode, selector: string) => [
  ...host.querySelectorAll<HTMLImageElement>(selector),
]

beforeEach(() => {
  vi.stubGlobal('localStorage', fakeStorage())
  vi.mocked(api.progressSavedWithin).mockResolvedValue()
  vi.mocked(library.status).mockResolvedValue({
    libraries: [{ id: 1, name: 'Volumes', scanned: true }],
    arrangement: topLevel(1),
    restricted: false,
  })
  vi.mocked(library.home).mockResolvedValue({
    continuing: [volume(1), volume(2, true)],
    added: [],
    read: [],
  })
  vi.mocked(library.grid).mockResolvedValue({
    series: [card(7, 'Seven'), card(8, 'Eight')],
    unfiled: [],
  })
  vi.mocked(library.oneSeries).mockImplementation((id) =>
    Promise.resolve(id === 8 ? EIGHT : SEVEN),
  )
  vi.mocked(workCurationApi.fetchWorkCuration).mockResolvedValue({
    slug: 'v1',
    title: 'Volume 1',
    volume: 1,
    volume_end: null,
    chapter_entry: false,
    between_volume: null,
    between_side: null,
    between_order: null,
    between_extra: false,
    between_end: null,
    series: { id: 7, title: 'Seven' },
    editions: [
      {
        key: 'raw',
        label: 'Raw',
        is_chapter_edition: true,
        matched: null,
        set: null,
        automatic: null,
        chapters: [
          {
            sha256: 'a'.repeat(64),
            path: '/manga/Seven/ch001.cbz',
            chapter_label: 'Chapter 1',
            pages: 20,
            start_page: 5,
            height: 1400,
            picked: false,
            shown_by: null,
            placement: null,
            can_split: false,
            split_pair_id: null,
            can_undo_hand: false,
            hand_sha256: null,
            spares: [],
          },
        ],
      },
    ],
    kept_apart: [],
    target_volumes: [],
  })
})

afterEach(() => {
  vi.unstubAllGlobals()
})

describe('the page under a reader', () => {
  it('shows the same covers of the series page a comic or a book was opened from, by its way out and by Back', async () => {
    const opened = [
      ['Volume 1', '/read/v1'],
      ['Volume 2', '/book/v2'],
    ] as const
    const ways = [
      [
        'the way out',
        async (host: HTMLElement) => {
          await press(host, 'in series 7')
          await press(host, 'leave')
        },
      ],
      ['Back', () => back()],
    ] as const
    for (const [name, path] of opened) {
      for (const [way, leave] of ways) {
        const host = await at('/series/7')
        const before = images(host, '.volumes img')
        expect(before).toHaveLength(3)
        await open(host, '.volumes', path)
        await leave(host)
        const shell = need(host, '.library')
        expect(
          [shell.style.display, host.querySelector('[data-testid="reader"]')],
          `${name}, by ${way}`,
        ).toEqual(['', null])
        const after = images(host, '.volumes img')
        expect(after).toHaveLength(3)
        after.forEach((img, i) => {
          expect(img, `${name}, by ${way}: cover ${i}`).toBe(before[i])
        })
      }
    }
  })

  it('draws the page under the reader hidden, with its own address', async () => {
    const host = await at('/series/7')
    await open(host, '.volumes', '/read/v1')
    const shell = host.querySelector<HTMLElement>('.library')
    expect([
      shell?.style.display,
      shell?.querySelector('h1')?.textContent,
    ]).toEqual(['none', 'Seven'])
  })

  it('keeps the Library view under a reader opened from it under “Where you came from”', async () => {
    storeBackFromReading('whereYouCameFrom')
    const host = await at('/')
    const before = images(host, '.continue img, .grid img')
    expect(before).toHaveLength(4)
    await open(host, '.continue', '/read/v1')
    await back()
    const after = images(host, '.continue img, .grid img')
    expect(after).toHaveLength(4)
    after.forEach((img, i) => {
      expect(img, `cover ${i}`).toBe(before[i])
    })
  })

  it('keeps nothing under a reader opened from the Library view under “Series page” until a series page is put under it', async () => {
    const host = await at('/')
    const [before] = images(host, '.grid img')
    await open(host, '.continue', '/read/v1')
    const reading = host.querySelector('.library')
    await back()
    const [after] = images(host, '.grid img')
    expect([reading, after === undefined, after === before]).toEqual([
      null,
      false,
      false,
    ])
  })

  it('drops the kept page where the way out lands elsewhere', async () => {
    const host = await at('/series/7')
    const before = images(host, '.volumes img')
    const mainBefore = host.querySelector('main')
    await open(host, '.volumes', '/read/v1')
    await press(host, 'in series 8')
    await press(host, 'leave')
    expect(host.querySelector('h1')?.textContent).toBe('Eight')
    expect([
      before[0].isConnected,
      host.querySelector('main') === mainBefore,
      heldCounts().pinned,
    ]).toEqual([false, false, 0])
  })

  it('holds the kept page’s reads past the idle bound, and lets them go once it is shown', async () => {
    const host = await at('/series/7')
    await open(host, '.volumes', '/read/v1')
    await act(async () => {
      await readSet(
        Array.from({ length: IDLE_KEPT + 1 }, (_, i) =>
          read(`/idle/${i}`, () => Promise.resolve(i)),
        ),
      )
    })
    // The page's four addresses: its series, View's reading direction, and the
    // shell's library status and version label (`ABOUT`). Unheld, all four go
    // with the oldest.
    expect([
      entryOf(seriesRead(7))?.answer?.series.title,
      entryOf(LIBRARY_STATUS)?.answer !== undefined,
      entryOf(ABOUT)?.answer !== undefined,
      heldCounts().pinned,
    ]).toEqual(['Seven', true, true, 4])
    await back()
    expect(heldCounts().pinned).toBe(0)
  })

  it('takes the title from the reader while it is open and from the page once it is shown', async () => {
    const host = await at('/series/7')
    await open(host, '.volumes', '/read/v1')
    const reading = document.title
    await back()
    expect([reading, document.title]).toEqual([
      'Reader — taiyaku',
      'Seven — taiyaku',
    ])
  })

  it('holds nothing once signed out under a kept page', async () => {
    let signOut = () => {}
    // Declared here: `useComponentExportOnlyModules` refuses one at module scope.
    function Gate() {
      const [signedIn, setSignedIn] = useState(true)
      signOut = () => setSignedIn(false)
      return signedIn ? <AppRoutes /> : null
    }
    const host = await at('/series/7', <Gate />)
    await open(host, '.volumes', '/read/v1')
    const reading = heldCounts().pinned
    await flush(() => signOut())
    expect([reading, heldCounts().pinned]).toEqual([4, 0])
  })
})

describe('the page shown again from under a reader', () => {
  const select = (host: HTMLElement, title: string) => async () => {
    await flush(() => need<HTMLButtonElement>(host, '.select-entry').click())
    await flush(() =>
      need<HTMLButtonElement>(
        host,
        `button[aria-label="${title}"][aria-pressed]`,
      ).click(),
    )
  }
  const read = (host: HTMLElement) => {
    const action = [...host.querySelectorAll('button')].find(
      (button) => button.textContent === 'Mark as read',
    )
    if (!action) throw new Error('no Mark as read button')
    return flush(() => action.click())
  }
  const go = async (to: string) => {
    await act(async () => navigate?.(to))
    await land()
  }

  it.each([
    { from: '/?library=1', to: '/', first: 'Seven', next: 'Eight' },
    { from: '/?q=Seven', to: '/?q=Eight', first: 'Seven', next: 'Eight' },
    { from: '/series/7', to: '/series/8', first: 'Volume 1', next: 'Volume 5' },
  ])(
    'lets a late mark refresh $to without cancelling its new selection',
    async ({ from, to, first, next }) => {
      vi.mocked(library.search).mockImplementation(async (q) => ({
        query: q,
        series: [q === 'Seven' ? SEVEN.series : EIGHT.series],
        unfiled: [],
      }))
      const answer = deferred<Response>()
      const fetch = vi.fn().mockReturnValue(answer.promise)
      vi.stubGlobal('fetch', fetch)
      serveFeed({ ended: 0, libraries: [] })
      const host = await at(from)
      await select(host, first)()
      await read(host)
      expect(fetch).toHaveBeenCalledTimes(1)
      await go(to)
      expect(host.textContent).not.toContain('1 selected')
      await select(host, next)()
      const before = [library.grid, library.search, library.oneSeries].map(
        (fn) => vi.mocked(fn).mock.calls.length,
      )
      await flush(() => answer.resolve(new Response(null, { status: 204 })))
      await land()
      expect(
        need(host, `button[aria-label="${next}"][aria-pressed]`).getAttribute(
          'aria-pressed',
        ),
      ).toBe('true')
      const after = [library.grid, library.search, library.oneSeries].map(
        (fn) => vi.mocked(fn).mock.calls.length,
      )
      const visibleRead = to.includes('/series') ? 2 : to.includes('?q') ? 1 : 0
      expect(after[visibleRead]).toBe(before[visibleRead] + 1)
      await back()
      expect(host.textContent).not.toContain('1 selected')
    },
  )

  it('drops selection on a retained page before an old mark finishes', async () => {
    const answer = deferred<Response>()
    vi.stubGlobal('fetch', vi.fn().mockReturnValue(answer.promise))
    const host = await at('/series/7')
    await select(host, 'Volume 1')()
    await read(host)
    const shell = need<HTMLElement>(host, '.library')
    await go('/read/v1')
    expect(shell.style.display).toBe('none')
    await back()
    expect(need(host, '.library')).toBe(shell)
    expect(host.textContent).not.toContain('1 selected')
    await select(host, 'Volume 2')()
    await flush(() => answer.resolve(new Response(null, { status: 204 })))
    expect(
      need(host, 'button[aria-label="Volume 2"]').getAttribute('aria-pressed'),
    ).toBe('true')
  })

  it('hears Escape after the More popover and the phone drawer', async () => {
    const who = {
      user_id: 1,
      admin: true,
      can_download: true,
      can_stream: true,
      can_stamp: false,
    }
    const host = await at(
      '/series/7',
      <GateContext value={{ who, signOut: () => undefined }}>
        <AppRoutes />
      </GateContext>,
    )
    await select(host, 'Volume 1')()
    const menu = need<HTMLButtonElement>(host, '.menu-button')
    const more = need<HTMLButtonElement>(host, 'button.account-button')
    const pressEscape = () =>
      flush(() => {
        document.activeElement?.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
    await flush(() => menu.click())
    await flush(() => more.click())
    expect(more.getAttribute('aria-expanded')).toBe('true')

    await pressEscape()
    expect(more.getAttribute('aria-expanded')).toBe('false')
    expect(menu.getAttribute('aria-expanded')).toBe('true')
    expect(host.textContent).toContain('1 selected')
    await pressEscape()
    expect(menu.getAttribute('aria-expanded')).toBe('false')
    expect(host.textContent).toContain('1 selected')
    await pressEscape()
    expect(host.textContent).not.toContain('1 selected')
  })

  it('drops a choice removed from view by a late library refresh', async () => {
    const answer = deferred<Response>()
    vi.stubGlobal('fetch', vi.fn().mockReturnValue(answer.promise))
    serveFeed({ ended: 0, libraries: [] })
    const host = await at('/')
    await select(host, 'Seven')()
    await read(host)
    await go('/?show=unread')
    await select(host, 'Seven')()
    vi.mocked(library.grid).mockResolvedValue({
      series: [{ ...card(7, 'Seven'), unread: 0 }, card(8, 'Eight')],
      unfiled: [],
    })
    await flush(() => answer.resolve(new Response(null, { status: 204 })))
    await land()
    expect(host.querySelector('button[aria-label="Seven"]')).toBeNull()
    expect(host.textContent).toContain('0 selected')
  })

  it('reads the series page again once on the way back, after the reader’s last progress save, drawing what it had until then', async () => {
    vi.mocked(library.oneSeries).mockClear()
    const host = await at('/series/7')
    const before = images(host, '.volumes img')
    const saved = deferred<void>()
    vi.mocked(api.progressSavedWithin).mockReturnValue(saved.promise)
    const answer = deferred<Awaited<ReturnType<typeof library.oneSeries>>>()
    vi.mocked(library.oneSeries).mockReturnValue(answer.promise)
    const sent = () => vi.mocked(library.oneSeries).mock.calls.length
    await open(host, '.volumes', '/read/v1')
    await back()
    const waiting = [sent(), images(host, '.volumes img').length]
    await flush(() => saved.resolve())
    await land()
    const asked = [sent(), images(host, '.volumes img').length]
    answer.resolve({ ...SEVEN, works: [...SEVEN.works, volume(4)] })
    await land()
    const after = images(host, '.volumes img')
    expect([waiting, asked, after.length]).toEqual([[1, 3], [2, 3], 4])
    before.forEach((img, i) => {
      expect(after[i], `cover ${i}`).toBe(img)
    })
  })

  it('closes a volume’s panel left open under the reader, and leaves focus on the body', async () => {
    storePanel('button')
    // Read, never answered: the panel draws "Reading…" meanwhile.
    vi.mocked(library.work).mockReturnValue(new Promise(() => {}))
    const host = await at('/series/7')
    const details = need<HTMLButtonElement>(
      host,
      'button[aria-label="details for Volume 2"]',
    )
    await flush(() => details.click())
    const opened = host.querySelector('.tile-panel') !== null
    await open(host, '.volumes', '/read/v1')
    await back()
    expect([
      opened,
      host.querySelector('.tile-panel'),
      document.activeElement,
    ]).toEqual([true, null, document.body])
  })

  it('draws the phone menu left open closed in the commit that shows the page', async () => {
    const host = await at('/series/7')
    const menu = need<HTMLButtonElement>(
      host,
      'button[aria-controls="library-menu"]',
    )
    await flush(() => menu.click())
    const shell = need(host, '.library')
    const opened = shell.classList.contains('menu-open')
    await act(async () => {
      await navigate?.('/read/v1')
    })
    await land()
    const records: MutationRecord[] = []
    const observer = new MutationObserver((list) => {
      records.push(...list)
    })
    observer.observe(shell, {
      attributeFilter: ['class', 'style'],
      attributeOldValue: true,
    })
    await back()
    records.push(...observer.takeRecords())
    observer.disconnect()
    // The record that takes the page's `display: none` away.
    const shown = records.findIndex(
      (r) =>
        r.attributeName === 'style' &&
        (r.oldValue ?? '').includes('display: none'),
    )
    expect([
      opened,
      shown >= 0,
      records
        .slice(shown + 1)
        .filter((r) => r.attributeName === 'class')
        .map((r) => r.oldValue),
      shell.classList.contains('menu-open'),
      document.activeElement === menu,
    ]).toEqual([true, true, [], false, false])
  })

  it('draws the View menu left open closed in the commit that shows the page', async () => {
    const host = await at('/series/7')
    const view = need<HTMLButtonElement>(host, 'button.view-button')
    const panel = need(host, '.view-panel')
    await flush(() => view.click())
    const opened = [view.getAttribute('aria-expanded'), panel.hidden]
    // No press outside the menu on the way in, as with the browser's Forward.
    await act(async () => {
      await navigate?.('/read/v1')
    })
    await land()
    const shell = need(host, '.library')
    const records: MutationRecord[] = []
    const observer = new MutationObserver((list) => {
      records.push(...list)
    })
    observer.observe(shell, {
      subtree: true,
      attributeFilter: ['style', 'hidden', 'aria-expanded'],
      attributeOldValue: true,
    })
    await back()
    records.push(...observer.takeRecords())
    observer.disconnect()
    // The record that takes the page's `display: none` away.
    const shown = records.findIndex(
      (r) =>
        r.target === shell &&
        r.attributeName === 'style' &&
        (r.oldValue ?? '').includes('display: none'),
    )
    expect([
      opened,
      shown >= 0,
      records
        .slice(shown + 1)
        .filter((r) => r.target === view || r.target === panel)
        .map((r) => r.attributeName),
      [view.getAttribute('aria-expanded'), panel.hidden],
    ]).toEqual([['true', false], true, [], ['false', true]])
  })

  it('keeps /works/:slug mounted hidden in <Activity> under Read and restores the exact node on Back', async () => {
    const host = await at('/works/v1')
    const rootBefore = need(host, '.work-curation')
    const readLink = need<HTMLAnchorElement>(
      host,
      'a.read-link[href="/read/v1?edition=raw&page=5"]',
    )
    await flush(() => readLink.click())
    await land()

    expect(host.querySelector('[data-testid="reader"]')).not.toBeNull()
    expect(need(host, '.library').style.display).toBe('none')
    expect(host.querySelector('.work-curation')).toBe(rootBefore)

    await back()
    expect([
      host.querySelector('[data-testid="reader"]'),
      need(host, '.library').style.display,
      host.querySelector('.work-curation') === rootBefore,
    ]).toEqual([null, '', true])
  })
})
