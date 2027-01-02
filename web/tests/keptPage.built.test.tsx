import { act } from 'react'
import {
  type InitialEntry,
  MemoryRouter,
  type NavigateFunction,
  useNavigate,
} from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import * as aboutApi from '../src/about'
import * as api from '../src/api'
import { BENEATH, BENEATH_ADDRESS, CAME_FROM } from '../src/back'
import * as library from '../src/library'
import {
  ABOUT,
  LIBRARY_STATUS,
  READING_DIRECTIONS,
  seriesRead,
  workCurationRead,
} from '../src/pageReads'
import {
  drawnAddresses,
  entryOf,
  heldCounts,
  IDLE_KEPT,
  read,
  readSet,
} from '../src/reads'
import { AppRoutes } from '../src/Routes'
import * as workCurationApi from '../src/workCuration'
import { ABOUT as ABOUT_ANSWER } from './support/about'
import { deferred, flush, land } from './support/async'
import { mount } from './support/mount'
import { fakeStorage } from './support/storage'
import { landRouteChunks } from './support/routeChunks'
import { topLevel } from './support/arrangement'

await landRouteChunks()

/**
 * A series page the tab never drew, built hidden under a reader once the
 * reader has drawn its first page: a Continue-row book's, which O431 puts
 * under the reader, and a reloaded reader's, from its mark. Through
 * `AppRoutes` under `MemoryRouter`; both readers are a stand-in that
 * reports what a reader reports only when one of its buttons is pressed,
 * names its tab as a reader does, and draws a read of its own from the
 * store.
 */

interface StandIn {
  onLeave: () => void
  onSeries?: (series: { id: number; title: string } | null) => void
  onDrawn?: () => void
}

/** The address the stand-in reader draws from the store. */
const OWN = '/reader/own'

const { standIn } = vi.hoisted(() => ({
  standIn: (
    { useEffect }: typeof import('react'),
    { useDocumentTitle }: typeof import('../src/title'),
    { subscribe }: typeof import('../src/reads'),
  ) =>
    function Reader({ onLeave, onSeries, onDrawn }: StandIn) {
      useEffect(() => subscribe('/reader/own', () => {}), [])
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
          <button type="button" onClick={() => onDrawn?.()}>
            drawn
          </button>
        </div>
      )
    },
}))

vi.mock('../src/App', async () => ({
  default: standIn(
    await import('react'),
    await import('../src/title'),
    await import('../src/reads'),
  ),
}))
vi.mock('../src/BookReader', async () => ({
  BookReader: standIn(
    await import('react'),
    await import('../src/title'),
    await import('../src/reads'),
  ),
}))
vi.mock('../src/about', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/about')>()),
  about: vi.fn(),
}))
vi.mock('../src/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/api')>()),
  progressSavedWithin: vi.fn(),
}))
vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  oneSeries: vi.fn(),
}))
vi.mock('../src/workCuration', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/workCuration')>()),
  fetchWorkCuration: vi.fn(),
}))

const thumb = (n: number) => `/api/works/v${n}/raw/pages/0/thumb?v=${n}`

/** Volume `n` in a raw and an English edition, read in the book reader where `book` says so. */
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
    {
      key: 'en',
      label: 'English',
      members: 1,
      pages: 180,
      missing: 0,
      cover: `${thumb(n)}0`,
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
  editions: 2,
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

let navigate: NavigateFunction | undefined

/** `AppRoutes` at `entries`, the one at `index` current, with the reads landed. */
async function at(
  entries: InitialEntry[],
  index = entries.length - 1,
): Promise<HTMLElement> {
  // Declared here: `useComponentExportOnlyModules` refuses one at module scope.
  function Nav() {
    navigate = useNavigate()
    return null
  }
  const host = mount(
    <MemoryRouter initialEntries={entries} initialIndex={index}>
      <AppRoutes />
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

/** The Library view, its Continue row's book opened, and the book's series named, so O431 puts the series page under it. */
async function continueBook(): Promise<HTMLElement> {
  const host = await at(['/'])
  await open(host, '.continue', '/book/v2')
  await press(host, 'in series 7')
  return host
}

const images = (host: ParentNode) => [
  ...host.querySelectorAll<HTMLImageElement>('.volumes img'),
]

const calls = (client: (...args: never[]) => unknown) =>
  vi.mocked(client).mock.calls

/** A reader's entry reloaded over the series page under it, with its mark. */
const reloaded = (mark: Record<string, string>): InitialEntry[] => [
  {
    pathname: '/series/7',
    search: '?edition=en&library=2',
    state: { [CAME_FROM]: '/' },
  },
  { pathname: '/read/v1', state: mark },
]

beforeEach(() => {
  vi.clearAllMocks()
  vi.stubGlobal('localStorage', fakeStorage())
  // The opening click's activation is fresh, so O431's rewrite runs as the
  // series is named.
  Object.defineProperty(navigator, 'userActivation', {
    configurable: true,
    value: { isActive: true },
  })
  vi.mocked(api.progressSavedWithin).mockResolvedValue()
  vi.mocked(aboutApi.about).mockResolvedValue(ABOUT_ANSWER)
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
    series: [card(7, 'Seven')],
    unfiled: [],
  })
  vi.mocked(library.oneSeries).mockResolvedValue(SEVEN)
  vi.mocked(workCurationApi.fetchWorkCuration).mockResolvedValue({
    slug: 'bisque ♡',
    title: 'Bisque ♡ v01',
    volume: 1,
    volume_end: null,
    chapter_entry: false,
    between_volume: null,
    between_side: null,
    between_order: null,
    between_extra: false,
    between_end: null,
    series: { id: 7, title: 'Seven' },
    editions: [],
    kept_apart: [],
    target_volumes: [],
  })
})

afterEach(() => {
  Reflect.deleteProperty(navigator, 'userActivation')
  vi.unstubAllGlobals()
})

describe('the series page a tab never drew, under a reader', () => {
  it('draws a Continue book’s series page hidden only once the book has drawn its first page, and shows those covers on Back', async () => {
    const host = await continueBook()
    const before = {
      series: [...calls(library.oneSeries)],
      status: calls(library.status).length,
      about: calls(aboutApi.about).length,
      page: host.querySelector('.library'),
    }
    await press(host, 'drawn')
    const shell = need(host, '.library')
    const drawn = images(host)
    expect([
      before,
      calls(library.oneSeries),
      calls(library.status).length,
      calls(aboutApi.about).length,
      shell.style.display,
      drawn.length,
    ]).toEqual([
      { series: [], status: 1, about: 1, page: null },
      [[7, undefined]],
      2,
      2,
      'none',
      3,
    ])
    await press(host, 'leave')
    const after = images(host)
    expect([
      host.querySelector('[data-testid="reader"]'),
      shell.isConnected,
      shell.style.display,
      after.length,
    ]).toEqual([null, true, '', 3])
    after.forEach((img, i) => {
      expect(img, `cover ${i}`).toBe(drawn[i])
    })
  })

  it('draws a reloaded reader’s series page hidden from its mark’s whole address', async () => {
    const host = await at(
      reloaded({
        [BENEATH]: '/series/7',
        [BENEATH_ADDRESS]: '/series/7?edition=en&library=2',
      }),
    )
    const early = [
      [...calls(library.oneSeries)],
      host.querySelector('.library'),
    ]
    await press(host, 'drawn')
    const drawn = images(host)
    expect([
      early,
      calls(library.oneSeries),
      need(host, '.library').style.display,
      drawn.map((img, i) =>
        img.getAttribute('src')?.startsWith(`${thumb(i + 1)}0`),
      ),
    ]).toEqual([[[], null], [[7, { library: 2 }]], 'none', [true, true, true]])
    await back()
    const after = images(host)
    expect([
      host.querySelector('[data-testid="reader"]'),
      need(host, '.library').style.display,
      after.length,
    ]).toEqual([null, '', 3])
    after.forEach((img, i) => {
      expect(img, `cover ${i}`).toBe(drawn[i])
    })
  })

  it('keeps nothing under a reloaded reader whose mark has no address', async () => {
    const host = await at(reloaded({ [BENEATH]: '/series/7' }))
    await press(host, 'drawn')
    expect([host.querySelector('.library'), calls(library.oneSeries)]).toEqual([
      null,
      [],
    ])
  })

  it('draws the series page as today on a Back before it is built, and the reads still out then mount nothing', async () => {
    const answer = deferred<Awaited<ReturnType<typeof library.oneSeries>>>()
    vi.mocked(library.oneSeries).mockReturnValue(answer.promise)
    const host = await continueBook()
    await press(host, 'drawn')
    const asked = calls(library.oneSeries).length
    await press(host, 'leave')
    const shells = [...host.querySelectorAll<HTMLElement>('.library')]
    answer.resolve(SEVEN)
    await land()
    const landed = [...host.querySelectorAll<HTMLElement>('.library')]
    expect([
      asked,
      shells.map((shell) => shell.style.display),
      landed.length,
      landed[0] === shells[0],
      landed[0]?.style.display,
      images(host).length,
    ]).toEqual([1, [''], 1, true, '', 3])
  })

  it('sets no title from the series page drawn hidden', async () => {
    const host = await continueBook()
    await press(host, 'drawn')
    const reading = [
      document.title,
      host.querySelector<HTMLElement>('.library')?.style.display,
    ]
    await press(host, 'leave')
    expect([reading, document.title]).toEqual([
      ['Reader — taiyaku', 'none'],
      'Seven — taiyaku',
    ])
  })

  it('holds exactly the addresses it read for the page while it is hidden, which are the ones the page draws once shown, with View’s reading direction', async () => {
    const host = await continueBook()
    await press(host, 'drawn')
    const held = heldCounts().pinned
    await act(async () => {
      await readSet(
        Array.from({ length: IDLE_KEPT + 1 }, (_, i) =>
          read(`/idle/${i}`, () => Promise.resolve(i)),
        ),
      )
    })
    const kept = [
      entryOf(seriesRead(7))?.answer?.series.title,
      entryOf(LIBRARY_STATUS)?.answer !== undefined,
      entryOf(ABOUT)?.answer !== undefined,
    ]
    const reading = drawnAddresses()
    await press(host, 'leave')
    expect([
      held,
      kept,
      reading,
      drawnAddresses().sort(),
      heldCounts().pinned,
    ]).toEqual([
      3,
      ['Seven', true, true],
      [OWN],
      [
        seriesRead(7).address,
        LIBRARY_STATUS.address,
        ABOUT.address,
        READING_DIRECTIONS.address,
      ].sort(),
      0,
    ])
  })

  it('draws a reloaded reader’s /works/:slug page hidden from its mark, decoding percent-escaped slugs cleanly', async () => {
    const workAddress = '/works/bisque%20%E2%99%A1'
    const host = await at([
      workAddress,
      {
        pathname: '/read/v1',
        search: '?edition=raw&page=3',
        state: {
          [CAME_FROM]: workAddress,
          [BENEATH_ADDRESS]: workAddress,
        },
      },
    ])
    expect(calls(workCurationApi.fetchWorkCuration)).toEqual([])
    await press(host, 'drawn')
    const built = need(host, '.work-curation')
    expect([
      calls(workCurationApi.fetchWorkCuration),
      need(host, '.library').style.display,
      built.querySelector('h1')?.textContent,
      entryOf(workCurationRead('bisque ♡'))?.answer?.slug,
    ]).toEqual([[['bisque ♡']], 'none', 'Volume 1', 'bisque ♡'])

    await back()
    expect([
      host.querySelector('[data-testid="reader"]'),
      need(host, '.library').style.display,
      host.querySelector('.work-curation'),
      calls(workCurationApi.fetchWorkCuration),
    ]).toEqual([null, '', built, [['bisque ♡'], ['bisque ♡']]])
  })
})
