/**
 * The routes whose screens come from chunks of their own (`routeChunks.ts`),
 * with a chunk held back: what a route draws while its chunk loads, once it
 * lands and when it does not; that no way into a reader commits a Suspense
 * fallback; which chunk a link to a reader fetches before it is followed;
 * and that a comic drawn from its chunk still draws page 1
 * over the page kept under it, and tells the route it has, whatever the
 * notes read does.
 *
 * **Every module is loaded afresh for each test** (`vi.resetModules`), and
 * the chunks' modules are mocked again for it (`vi.doMock`): a chunk lands
 * once per module graph, so a second test in one graph would find it landed
 * already. vitest keeps a `vi.mock`'s module across the reset, so the
 * hoisted ports below are the ones every graph calls; anything a test hands
 * a graph by identity, such as `GateContext`, is taken from that graph.
 *
 * The comic reader is the real `App`, with `resolver.ts` and `taiyaku-wasm`
 * mocked for the reason `App.test.tsx` gives. The book reader is a stand-in:
 * what is asked of it here is only whether and when the route draws it.
 */
import { act, type ReactNode, type SuspenseProps } from 'react'
import {
  type InitialEntry,
  MemoryRouter,
  type NavigateFunction,
  useNavigate,
} from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { BENEATH, BENEATH_ADDRESS, CAME_FROM } from '../src/back'
import type { SeriesCard, WorkCard, WorkDetail } from '../src/library'
import { ABOUT } from './support/about'
import { withoutAct } from './support/act'
import { deferred, settleUntil } from './support/async'
import { fakeResolver, whole } from './support/fixtures'
import { mount, rerender } from './support/mount'
import { serveFeed } from './support/scanFeed'
import { fakeStorage } from './support/storage'
import { holdTheClock, pass, WAIT_DRAWN_AFTER_MS } from './support/wait'

const ports = vi.hoisted(() => ({
  getSidecarWithEtag: vi.fn(),
  getProgressPositions: vi.fn(),
  getNotes: vi.fn(),
  putNotes: vi.fn(),
  putProgress: vi.fn(),
  wasmResolver: vi.fn(),
  ensureWasmInit: vi.fn(),
  work: vi.fn(),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  search: vi.fn(),
  oneSeries: vi.fn(),
  about: vi.fn(),
}))

/** How many Suspense fallbacks have committed in this test. */
const fallbacks = vi.hoisted(() => ({ committed: 0 }))

// Every `Suspense` drawn here, with a fallback that counts its commits. React
// holds the reveal after a fallback for 300 ms from that fallback's commit
// (`FALLBACK_THROTTLE_MS` in react-dom), which jsdom cannot time: a way into
// a reader that commits no fallback has no such hold.
vi.mock('react', async (importOriginal) => {
  const react = await importOriginal<typeof import('react')>()
  function Counted({ children }: { children?: ReactNode }) {
    react.useLayoutEffect(() => {
      fallbacks.committed += 1
    }, [])
    return children
  }
  return {
    ...react,
    Suspense: ({ fallback, ...props }: SuspenseProps) =>
      react.createElement(react.Suspense, {
        ...props,
        fallback: react.createElement(Counted, null, fallback),
      }),
  }
})

vi.mock('taiyaku-wasm', () => ({
  default: async () => undefined,
  WasmSidecar: {
    fromJson: () => {
      throw new Error(
        'taiyaku-wasm is mocked: nothing here may build a real sidecar',
      )
    },
  },
}))
vi.mock('../src/resolver', () => ({
  wasmResolver: ports.wasmResolver,
  ensureWasmInit: ports.ensureWasmInit,
}))
vi.mock('../src/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/api')>()),
  getSidecarWithEtag: ports.getSidecarWithEtag,
  getProgressPositions: ports.getProgressPositions,
  getProgressState: async (work: string) => ({
    positions: await ports.getProgressPositions(work),
  }),
  getNotes: ports.getNotes,
  putNotes: ports.putNotes,
  putProgress: ports.putProgress,
}))
vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  work: ports.work,
  status: ports.status,
  home: ports.home,
  grid: ports.grid,
  search: ports.search,
  oneSeries: ports.oneSeries,
}))
vi.mock('../src/about', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/about')>()),
  about: ports.about,
}))

/**
 * How long a test waits for what a chunk brings. A chunk's module is fetched
 * from vitest's server, which on a loaded machine can take seconds, so every
 * test in the file has room for a few of these.
 */
const WAIT = 20_000
vi.setConfig({ testTimeout: 3 * WAIT })

// jsdom carries neither; stubbed as `App.test.tsx` stubs them.
class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}
globalThis.ResizeObserver ??=
  StubResizeObserver as unknown as typeof ResizeObserver
Element.prototype.scrollIntoView ??= () => {}

/** A chunk's module, held until `open` is called, as a slow fetch holds it. */
interface Held {
  readonly landed: Promise<void>
  readonly open: () => void
}

function held(): Held {
  let open!: () => void
  const landed = new Promise<void>((resolve) => {
    open = resolve
  })
  return { landed, open }
}

/** The chunks this file holds back, how often each was fetched, and which fail. */
let chunks: {
  app: Held
  book: Held
  config: Held
  proposals: Held
  account: Held
  about: Held
  licence: Held
  holdAccount: boolean
  appAsked: number
  bookAsked: number
  bookFails: boolean
  configFails: boolean
}

/** A comic in one edition of six pages. */
const SIDECAR = JSON.stringify({
  work: { reading: 'rtl' },
  editions: { raw: {} },
  hub: 'raw',
  alignments: [],
})

/** Volume `n`, read in the book reader where `book` says so. */
const volume = (n: number, book = false): WorkCard => ({
  id: n,
  slug: `v${n}`,
  title: `Volume ${n}`,
  volume: n,
  aligned: false,
  pages: 6,
  editions: [
    {
      key: 'raw',
      label: 'Raw',
      members: 1,
      pages: 6,
      missing: 0,
      cover: `/api/works/v${n}/raw/pages/0/thumb?v=${n}`,
      ...(book && { book: true }),
    },
  ],
  opens: 'raw',
  unread: true,
})

const SEVEN_CARD: SeriesCard = {
  id: 7,
  title: 'Seven',
  works: 2,
  editions: 1,
  aligned: 0,
  added: 7,
  unread: 2,
  cover: '/api/works/v1/raw/pages/0/thumb?v=1',
}

/** `/api/library/works/v1`: in no series, so the reader names none. */
const DETAIL: WorkDetail = {
  ...volume(1),
  series: null,
  alignments: [],
}

const ADMIN = {
  who: {
    user_id: 1,
    admin: true,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  signOut: () => {},
}

const NON_ADMIN = {
  ...ADMIN,
  who: { ...ADMIN.who, admin: false },
}

beforeEach(() => {
  vi.resetModules()
  vi.clearAllMocks()
  fallbacks.committed = 0
  vi.stubGlobal('localStorage', fakeStorage())
  chunks = {
    app: held(),
    book: held(),
    config: held(),
    proposals: held(),
    account: held(),
    about: held(),
    licence: held(),
    holdAccount: false,
    appAsked: 0,
    bookAsked: 0,
    bookFails: false,
    configFails: false,
  }
  vi.doMock('../src/App', async (importOriginal) => {
    chunks.appAsked += 1
    await chunks.app.landed
    return importOriginal()
  })
  vi.doMock('../src/BookReader', async () => {
    chunks.bookAsked += 1
    await chunks.book.landed
    if (chunks.bookFails) throw new Error('no such chunk')
    // The book reader: what it was handed, and its way out.
    return {
      BookReader: ({
        work,
        onLeave,
      }: {
        work: string
        onLeave: () => void
      }) => (
        <div data-testid="book">
          {work}
          <button type="button" onClick={onLeave}>
            leave
          </button>
        </div>
      ),
    }
  })
  vi.doMock('../src/Config.tsx', async (importOriginal) => {
    await chunks.config.landed
    if (chunks.configFails) throw new Error('no such chunk')
    return importOriginal()
  })
  vi.doMock('../src/Proposals', async () => {
    await chunks.proposals.landed
    return {
      Proposals: () => <div data-testid="proposals-loaded" />,
    }
  })
  vi.doMock('../src/Account', async (importOriginal) => {
    if (!chunks.holdAccount) return importOriginal()
    await chunks.account.landed
    return {
      Account: ({ placement }: { placement?: 'page' | 'panel' }) => (
        <div
          data-testid="account-loaded"
          data-placement={placement ?? 'panel'}
        />
      ),
    }
  })
  vi.doMock('../src/About.tsx', async () => {
    await chunks.about.landed
    return {
      About: () => <div data-testid="about-loaded" />,
    }
  })
  vi.doMock('../src/Licence', async () => {
    await chunks.licence.landed
    return {
      Licence: () => <div data-testid="licence-loaded" />,
    }
  })
  ports.getSidecarWithEtag.mockResolvedValue({ json: SIDECAR, etag: 's1' })
  ports.getProgressPositions.mockResolvedValue([
    { edition: 'raw', slot: 0, updated: 'now' },
  ])
  ports.getNotes.mockResolvedValue({
    doc: { work: 'v1', notes: [] },
    etag: 'n1',
  })
  ports.putProgress.mockResolvedValue({ kind: 'saved' })
  ports.putNotes.mockImplementation(async (_w, _e, doc) => ({
    doc,
    etag: 'n2',
  }))
  ports.wasmResolver.mockImplementation(async () =>
    fakeResolver({ raw: whole(6) }, {}),
  )
  ports.ensureWasmInit.mockResolvedValue(undefined)
  ports.work.mockResolvedValue(DETAIL)
  ports.status.mockResolvedValue({
    libraries: [{ id: 1, name: 'Volumes', scanned: true }],
    arrangement: [{ kind: 'library', id: 1 }],
    restricted: false,
  })
  ports.home.mockResolvedValue({
    continuing: [volume(1), volume(2, true)],
    added: [],
    read: [],
  })
  ports.grid.mockResolvedValue({ series: [SEVEN_CARD], unfiled: [volume(9)] })
  ports.search.mockResolvedValue({ series: [], unfiled: [], query: '' })
  ports.oneSeries.mockResolvedValue({
    series: { ...SEVEN_CARD, titles: [] },
    works: [volume(1), volume(2, true)],
  })
  ports.about.mockResolvedValue(ABOUT)
})

afterEach(() => {
  vi.unstubAllGlobals()
})

/** Lets what is in flight land, inside `act`. */
async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0))
  })
}

/**
 * What draws `AppRoutes` from this test's module graph at a list of
 * entries, the last current, in one render. Handed back rather than drawn
 * here, so a test can look at that render before anything else runs.
 */
async function routes() {
  const [{ AppRoutes }, { GateContext }] = await Promise.all([
    import('../src/Routes'),
    import('../src/gate'),
  ])
  // Declared here: `useComponentExportOnlyModules` refuses one at module scope.
  function Nav() {
    navigate = useNavigate()
    return null
  }
  return (entries: InitialEntry[], account = ADMIN) => (
    <GateContext value={account}>
      <MemoryRouter initialEntries={entries} initialIndex={entries.length - 1}>
        <AppRoutes />
        <Nav />
      </MemoryRouter>
    </GateContext>
  )
}

/** The router's `navigate`, from the routes last drawn. */
let navigate: NavigateFunction | undefined

/** `AppRoutes` at `entries`, with what it reads landed. */
async function at(entries: InitialEntry[]): Promise<HTMLElement> {
  const host = mount((await routes())(entries))
  await settle()
  await settle()
  return host
}

function need<T extends Element = HTMLElement>(
  host: ParentNode,
  selector: string,
): T {
  const found = host.querySelector<T>(selector)
  if (!found) throw new Error(`no ${selector}`)
  return found
}

/** Waits, outside `act`, until `holds`; throws naming `what` after `WAIT`. */
async function outsideAct(what: string, holds: () => boolean) {
  const end = performance.now() + WAIT
  while (!holds()) {
    if (performance.now() > end) throw new Error(`${what}: not drawn`)
    await new Promise((resolve) => setTimeout(resolve, 10))
  }
}

/** The pages the comic reader draws, by `src`. */
const pages = (host: HTMLElement) =>
  [...host.querySelectorAll('.reader-route .page-area img')].map(
    (img) => img.getAttribute('src') ?? '',
  )

/** What the black ground holds: `undefined` with no ground drawn. */
const ground = (host: HTMLElement) =>
  host.querySelector('.reader-route')?.childElementCount

/** The notes read answering as `how` says. */
function notesRead(how: string) {
  if (how === 'fails')
    ports.getNotes.mockRejectedValue(new Error('notes are down'))
  else ports.getNotes.mockReturnValue(new Promise(() => {}))
}

const NOTES = ['fails', 'never answers']

describe('a comic opened while its chunk loads', () => {
  it.each(NOTES)(
    'keeps the black ground over the series page hidden under it, then draws page 1 when the notes read %s',
    async (how) => {
      const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
      notesRead(how)
      const host = await at(['/series/7'])
      await act(async () => {
        need<HTMLAnchorElement>(host, '.volumes a[href="/read/v1"]').click()
      })
      await settle()
      const loading = {
        ground: ground(host),
        page: need(host, '.library').style.display,
        asked: chunks.appAsked,
      }
      chunks.app.open()
      await settleUntil('page 1', () => pages(host).length > 0, WAIT)
      expect([
        loading,
        pages(host),
        need(host, '.library').style.display,
        host.querySelector('.reader-route > main.reader') !== null,
      ]).toEqual([
        { ground: 0, page: 'none', asked: 1 },
        [expect.stringContaining('/v1/raw/pages/0')],
        'none',
        true,
      ])
      logged.mockRestore()
    },
  )

  it.each(NOTES)(
    'tells the route once page 1 has loaded, which builds the series page its mark names, hidden, when the notes read %s',
    async (how) => {
      const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
      notesRead(how)
      const host = await at([
        { pathname: '/series/7', state: { [CAME_FROM]: '/' } },
        {
          pathname: '/read/v1',
          state: { [BENEATH]: '/series/7', [BENEATH_ADDRESS]: '/series/7' },
        },
      ])
      const loading = {
        ground: ground(host),
        page: host.querySelector('.library'),
      }
      chunks.app.open()
      await settleUntil('page 1', () => pages(host).length > 0, WAIT)
      const unbuilt = host.querySelector('.library')
      act(() => {
        need(host, '.reader-route .page-area img').dispatchEvent(
          new Event('load'),
        )
      })
      await settleUntil(
        'the series page',
        () => host.querySelector('.library') !== null,
        WAIT,
      )
      expect([
        loading,
        unbuilt,
        ports.oneSeries.mock.calls,
        need(host, '.library').style.display,
        pages(host),
      ]).toEqual([
        { ground: 0, page: null },
        null,
        [[7, undefined]],
        'none',
        [expect.stringContaining('/v1/raw/pages/0')],
      ])
      logged.mockRestore()
    },
  )

  it('draws a comic whose chunk has landed in the render that reaches it', async () => {
    chunks.app.open()
    const { LazyApp } = await import('../src/routeChunks')
    await LazyApp.load()
    const draw = await routes()
    const host = mount(draw(['/read/v1']))
    const asked = ports.getSidecarWithEtag.mock.calls.length
    await settleUntil('page 1', () => pages(host).length > 0, WAIT)
    expect(asked).toBe(1)
  })

  // React's development build, which every test project and `pnpm dev`
  // run, draws a chunk that lands while the route's lazy screen waits under
  // that lazy screen. A real click, outside `act`, with the chunk's module
  // already in this graph, lands it so; the reader naming its series then
  // draws the route again, which must not mount the reader again.
  it('opens a comic whose chunk lands as the route first draws it once, though the route draws again', async () => {
    ports.work.mockResolvedValue({
      ...DETAIL,
      series: { id: 7, title: 'Seven' },
    })
    chunks.app.open()
    await import('../src/App')
    const host = await at(['/series/7'])
    let reader: Element | null = null
    await withoutAct(async () => {
      need<HTMLAnchorElement>(host, '.volumes a[href="/read/v1"]').click()
      await outsideAct('page 1', () => pages(host).length > 0)
      reader = host.querySelector('.reader-route > main.reader')
      await outsideAct('the work read', () => ports.work.mock.calls.length > 0)
      await new Promise((resolve) => setTimeout(resolve, 300))
    })
    expect([
      ports.getSidecarWithEtag.mock.calls.length,
      reader !== null &&
        host.querySelector('.reader-route > main.reader') === reader,
    ]).toEqual([1, true])
  })
})

/** Each way into a reader whose chunk has not landed, and the reader it opens. */
const WAYS_IN = [
  { way: 'a comic opened at its address', entries: ['/read/v1'], comic: true },
  { way: 'a book opened at its address', entries: ['/book/v2'], comic: false },
  {
    way: 'a tap on a comic’s link',
    entries: ['/series/7'],
    link: '/read/v1',
    comic: true,
  },
  {
    way: 'a tap on a book’s link',
    entries: ['/series/7'],
    link: '/book/v2',
    comic: false,
  },
]

describe('the way into a reader whose chunk has not landed', () => {
  it.each(WAYS_IN)(
    'draws the reader’s ground and commits no fallback, for $way, then the reader',
    async ({ entries, link, comic }) => {
      const host = await at(entries)
      if (link !== undefined) {
        await act(async () => {
          need<HTMLAnchorElement>(host, `.volumes a[href="${link}"]`).click()
        })
        await settle()
      }
      const loading = {
        ground: comic
          ? ground(host) === 0
          : host.querySelector('main.reader.book-reader[aria-busy="true"]') !==
            null,
        fallbacks: fallbacks.committed,
      }
      if (comic) chunks.app.open()
      else chunks.book.open()
      await settleUntil(
        'the reader',
        () =>
          comic
            ? pages(host).length > 0
            : host.querySelector('[data-testid="book"]') !== null,
        WAIT,
      )
      expect([loading, fallbacks.committed]).toEqual([
        { ground: true, fallbacks: 0 },
        0,
      ])
    },
  )

  it('reads the sidecar once for a comic opened at its address before its chunk lands, though the route draws again', async () => {
    ports.work.mockResolvedValue({
      ...DETAIL,
      series: { id: 7, title: 'Seven' },
    })
    const host = await at(['/read/v1'])
    chunks.app.open()
    await settleUntil('page 1', () => pages(host).length > 0, WAIT)
    const reader = host.querySelector('.reader-route > main.reader')
    await settleUntil(
      'the work read',
      () => ports.work.mock.calls.length > 0,
      WAIT,
    )
    await settle()
    expect([
      ports.getSidecarWithEtag.mock.calls.length,
      reader !== null &&
        host.querySelector('.reader-route > main.reader') === reader,
    ]).toEqual([1, true])
  })
})

describe('a book opened while its chunk loads', () => {
  it('draws the reader’s busy root, which grounds the page black, until the chunk lands', async () => {
    const host = await at(['/book/v2'])
    const loading = [
      host.querySelector('main.reader.book-reader[aria-busy="true"]') !== null,
      host.querySelector('[data-testid="book"]'),
    ]
    chunks.book.open()
    await settleUntil(
      'the book',
      () => host.querySelector('[data-testid="book"]') !== null,
      WAIT,
    )
    expect([
      loading,
      host.querySelector('main[aria-busy]'),
      need(host, '[data-testid="book"]').textContent,
    ]).toEqual([[true, null], null, 'v2leave'])
  })
})

describe('a page opened while its chunk loads', () => {
  it('opens in the shell the page before it drew, its main the same element', async () => {
    chunks.config.open()
    const host = await at(['/'])
    const main = need(host, '.library > main')
    await act(async () => {
      await navigate?.('/config')
    })
    await settleUntil(
      'the page',
      () => host.querySelector('.library > main .config .libraries') !== null,
      WAIT,
    )
    expect(need(host, '.library > main')).toBe(main)
  })

  it('keeps the shell drawn with its configuration sub-nav until the chunk lands, drawing Loading… only at 200 ms', async () => {
    const draw = await routes()
    holdTheClock()
    const host = mount(draw(['/config/rules']))
    expect(host.querySelector('.sidebar')).not.toBeNull()
    expect(host.querySelector('.library > main .config')).not.toBeNull()
    expect(
      host.querySelector('.library > main .config-nav a[aria-current="page"]')
        ?.textContent,
    ).toBe('Rules')
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(WAIT_DRAWN_AFTER_MS - 1)
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(1)
    expect(
      host.querySelector('.library > main [role="status"]')?.textContent,
    ).toBe('Loading…')

    vi.useRealTimers()
    chunks.config.open()
    await settleUntil(
      'the page',
      () => host.querySelector('.library > main .config .rule-editor') !== null,
      WAIT,
    )
  })

  it('draws Proposals heading immediately for an admin, and Loading… only at 200 ms, while its chunk loads', async () => {
    const draw = await routes()
    holdTheClock()
    const host = mount(draw(['/proposals']))
    expect(
      host.querySelector('.library > main .proposals > h1')?.textContent,
    ).toBe('Proposals')
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(WAIT_DRAWN_AFTER_MS - 1)
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(1)
    expect(
      host.querySelector('.library > main [role="status"]')?.textContent,
    ).toBe('Loading…')

    vi.useRealTimers()
    chunks.proposals.open()
    await settleUntil(
      'the page',
      () => host.querySelector('[data-testid="proposals-loaded"]') !== null,
      WAIT,
    )
  })

  it('draws no Proposals ground for a non-admin while its chunk loads', async () => {
    const draw = await routes()
    holdTheClock()
    const host = mount(draw(['/proposals'], NON_ADMIN))
    expect(host.querySelector('.library > main .proposals')).toBeNull()
    expect(host.querySelector('.library > main h1')).toBeNull()
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(WAIT_DRAWN_AFTER_MS)
    expect(host.querySelector('.library > main .proposals')).toBeNull()
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    vi.useRealTimers()
    chunks.proposals.open()
    await settleUntil(
      'the page',
      () => host.querySelector('[data-testid="proposals-loaded"]') !== null,
      WAIT,
    )
  })

  it('draws Account heading immediately for placement="page" and Loading… only at 200 ms while its chunk loads', async () => {
    chunks.holdAccount = true
    const draw = await routes()
    holdTheClock()
    const host = mount(draw(['/account']))
    expect(
      host.querySelector(
        '.library > main section.account[aria-label="Account"] h1.page-title',
      )?.textContent,
    ).toBe('Account')
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(WAIT_DRAWN_AFTER_MS - 1)
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(1)
    expect(
      host.querySelector('.library > main [role="status"]')?.textContent,
    ).toBe('Loading…')

    vi.useRealTimers()
    chunks.account.open()
    await settleUntil(
      'the page',
      () =>
        host.querySelector(
          '[data-testid="account-loaded"][data-placement="page"]',
        ) !== null,
      WAIT,
    )
  })

  it.each([
    ['placement="panel"', 'panel' as const],
    ['omitted placement (defaults to panel)', undefined],
  ])(
    'draws no Account ground for %s while its chunk loads',
    async (_label, placement) => {
      chunks.holdAccount = true
      const { LazyAccount } = await import('../src/routeChunks')
      holdTheClock()
      const host = mount(
        <LazyAccount
          placement={placement}
          visible
          onClose={() => {}}
          onSignedOut={() => {}}
        />,
      )
      expect(host.childElementCount).toBe(0)

      pass(WAIT_DRAWN_AFTER_MS)
      expect(host.childElementCount).toBe(0)

      vi.useRealTimers()
      chunks.account.open()
      await settleUntil(
        'the panel',
        () =>
          host.querySelector(
            '[data-testid="account-loaded"][data-placement="panel"]',
          ) !== null,
        WAIT,
      )
    },
  )

  it('draws About heading immediately and Loading… only at 200 ms while its chunk loads', async () => {
    const draw = await routes()
    holdTheClock()
    const host = mount(draw(['/about']))
    expect(
      host.querySelector(
        '.library > main section.about[aria-label="About"] h1.page-title',
      )?.textContent,
    ).toBe('About')
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(WAIT_DRAWN_AFTER_MS - 1)
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(1)
    expect(
      host.querySelector('.library > main [role="status"]')?.textContent,
    ).toBe('Loading…')

    vi.useRealTimers()
    chunks.about.open()
    await settleUntil(
      'the page',
      () => host.querySelector('[data-testid="about-loaded"]') !== null,
      WAIT,
    )
  })

  it('draws Licence heading and ‹ About back link immediately, and Loading… only at 200 ms, while its chunk loads', async () => {
    const draw = await routes()
    holdTheClock()
    const host = mount(draw(['/about/licence']))
    expect(
      host.querySelector(
        '.library > main section.about.licence[aria-label="Licence"] h1.page-title',
      )?.textContent,
    ).toBe('Licence')
    const back = host.querySelector('.library > main p.back a')
    expect(back?.textContent).toBe('‹ About')
    expect(back?.getAttribute('href')).toBe('/about')
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(WAIT_DRAWN_AFTER_MS - 1)
    expect(host.querySelector('.library > main [role="status"]')).toBeNull()

    pass(1)
    expect(
      host.querySelector('.library > main [role="status"]')?.textContent,
    ).toBe('Loading…')

    vi.useRealTimers()
    chunks.licence.open()
    await settleUntil(
      'the page',
      () => host.querySelector('[data-testid="licence-loaded"]') !== null,
      WAIT,
    )
  })
})

describe('a chunk that does not load', () => {
  it('says on the reader’s black that the reader was not loaded, with its way out', async () => {
    chunks.bookFails = true
    chunks.book.open()
    const host = await at(['/', '/book/v2'])
    await settleUntil(
      'the alert',
      () => host.querySelector('[role="alert"]') !== null,
      WAIT,
    )
    const said = need(host, 'main.reader [role="alert"]').textContent
    await act(async () => {
      need<HTMLButtonElement>(host, 'main.reader button').click()
    })
    await settle()
    expect([
      said,
      host.querySelector('main.reader'),
      host.querySelector('.library') !== null,
    ]).toEqual([
      'The reader was not loaded; reload the page to try again.',
      null,
      true,
    ])
  })

  it('logs why a reader’s chunk did not load', async () => {
    const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
    chunks.bookFails = true
    chunks.book.open()
    const host = await at(['/book/v2'])
    await settleUntil(
      'the alert',
      () => host.querySelector('[role="alert"]') !== null,
      WAIT,
    )
    // vitest hands a failing mock's error on as the cause of its own.
    const names = (said: unknown): boolean =>
      said instanceof Error &&
      (said.message.includes('no such chunk') || names(said.cause))
    const why = logged.mock.calls.flat().find(names)
    logged.mockRestore()
    expect(why).toBeInstanceOf(Error)
  })

  it('says in the shell, which stays drawn, that a page was not loaded', async () => {
    chunks.configFails = true
    chunks.config.open()
    const host = await at(['/config'])
    await settleUntil(
      'the alert',
      () => host.querySelector('[role="alert"]') !== null,
      WAIT,
    )
    expect([
      host.querySelector('.sidebar') !== null,
      need(host, '.library > main [role="alert"]').textContent,
    ]).toEqual([
      true,
      'This page was not loaded; reload the page to try again.',
    ])
  })

  it('fetches a reader’s chunk again at its route once a fetch ahead of it failed', async () => {
    chunks.bookFails = true
    chunks.book.open()
    const { LazyBookReader, preloadReaderForPath } = await import(
      '../src/routeChunks'
    )
    preloadReaderForPath('/book/v2')
    const ahead = await LazyBookReader.load().then(
      () => 'landed',
      () => 'failed',
    )
    chunks.bookFails = false
    const host = await at(['/book/v2'])
    await settleUntil(
      'the book',
      () => host.querySelector('[data-testid="book"]') !== null,
      WAIT,
    )
    expect([ahead, chunks.bookAsked]).toEqual(['failed', 2])
  })
})

describe('preloadReaderForPath', () => {
  it('fetches the comic reader’s chunk for /read/…, the book reader’s for /book/…, each once, and no chunk for any other address', async () => {
    chunks.app.open()
    chunks.book.open()
    const { preloadReaderForPath } = await import('../src/routeChunks')
    const asked = () => [chunks.appAsked, chunks.bookAsked]
    for (const path of ['/', '/series/7', '/config', '/read', '/book/']) {
      preloadReaderForPath(path)
    }
    preloadReaderForPath('/read/v1')
    await settleUntil('the comic’s chunk', () => chunks.appAsked > 0, WAIT)
    const comic = asked()
    preloadReaderForPath('/book/v2')
    await settleUntil('the book’s chunk', () => chunks.bookAsked > 0, WAIT)
    const book = asked()
    preloadReaderForPath('/read/v1')
    preloadReaderForPath('/book/v2')
    await settle()
    expect([comic, book, asked()]).toEqual([
      [1, 0],
      [1, 1],
      [1, 1],
    ])
  })
})

describe('the speculative book at a committed route', () => {
  async function pending(work = 'v2') {
    const cache = await import('../src/bookPreload')
    const response = deferred<Response>()
    const fetch = vi
      .fn<typeof globalThis.fetch>()
      .mockImplementation(async (url, init) => {
        if (url === '/api/me/reading-direction')
          return Response.json({ user_id: 1, entries: [] })
        return new Headers(init?.headers).get('if-none-match') === '"book"'
          ? new Response(null, { status: 304, headers: { etag: '"book"' } })
          : response.promise
      })
    vi.stubGlobal('fetch', fetch)
    cache.preloadBook(work)
    const signal = fetch.mock.calls[0][1]?.signal
    if (!signal) throw new Error('No speculative request signal')
    return { cache, response, signal }
  }

  it.each(['/book/v3', '/read/v2'])(
    'leaves a pending preload for a different reader before the new chunk resolves (%s)',
    async (path) => {
      await at(['/'])
      const { signal, cache } = await pending()
      try {
        await act(async () => navigate?.(path))
        expect(signal.aborted).toBe(true)
      } finally {
        cache.clearBookPreload()
      }
    },
  )

  it('preserves an unclaimed entry across library routes', async () => {
    await at(['/'])
    const { cache, response, signal } = await pending()
    try {
      await act(async () => navigate?.('/series/7'))
      await act(async () => navigate?.('/?library=1'))
      response.resolve(Response.json({}, { headers: { etag: '"book"' } }))
      const body = await cache.takeBookPreload('v2', () => true)
      expect(await body?.text()).toBe('{}')
      expect(signal.aborted).toBe(false)
    } finally {
      cache.clearBookPreload()
    }
  })

  it.each(['an unclaimed', 'a claimed'] as const)(
    'abandons %s request when backing out',
    async (claim) => {
      const host = await at(['/'])
      const { cache, signal } = await pending()
      try {
        await act(async () => navigate?.('/book/%762'))
        expect(host.querySelector('[data-testid="book"]')).toBeNull()
        expect(signal.aborted).toBe(false)
        const claimed =
          claim === 'a claimed'
            ? cache.takeBookPreload('v2', () => true)
            : undefined
        if (claim === 'a claimed') expect(claimed).toBeInstanceOf(Promise)
        const outcome = claimed?.catch((error: unknown) => error)
        await act(async () => navigate?.(-1))
        expect(signal.aborted).toBe(true)
        if (outcome) expect(await outcome).toMatchObject({ name: 'AbortError' })
      } finally {
        cache.clearBookPreload()
      }
    },
  )
})

/** Each link that opens a reader, where it is drawn, and the reader it opens. */
const LINKS = [
  {
    link: 'a Continue card',
    address: '/',
    selector: '.continue a[href="/read/v1"]',
    comic: true,
  },
  {
    link: 'a book’s Continue card',
    address: '/',
    selector: '.continue a[href="/book/v2"]',
    comic: false,
  },
  {
    link: 'a work in no series, in the library’s grid',
    address: '/',
    selector: '.grid a[href="/read/v9"]',
    comic: true,
  },
  {
    link: 'a volume in the series page’s grid',
    address: '/series/7',
    selector: '.volumes a[href="/book/v2"]',
    comic: false,
  },
  {
    link: 'a volume in the series page’s table',
    address: '/series/7',
    selector: 'table.editions a[href="/read/v1"]',
    comic: true,
    layout: 'table',
  },
]

describe('a link to a reader', () => {
  /** The chunk focus reaching the link fetched, by the reader it is for. */
  async function fetchedOnFocus({
    address,
    selector,
    layout,
  }: (typeof LINKS)[number]) {
    chunks.app.open()
    chunks.book.open()
    if (layout !== undefined) {
      localStorage.setItem('taiyaku.prefs.browse', JSON.stringify({ layout }))
    }
    const host = await at([address])
    act(() => {
      need<HTMLAnchorElement>(host, selector).focus()
    })
    await settleUntil(
      'a chunk',
      () => chunks.appAsked + chunks.bookAsked > 0,
      WAIT,
    )
    await settle()
    return { comic: chunks.appAsked, book: chunks.bookAsked }
  }

  it.each(LINKS)(
    'fetches its reader’s chunk as focus reaches $link',
    async (site) => {
      expect(await fetchedOnFocus(site)).toEqual(
        site.comic ? { comic: 1, book: 0 } : { comic: 0, book: 1 },
      )
    },
  )
})

describe('the pointer’s dwell on a link to a reader', () => {
  afterEach(() => {
    vi.useRealTimers()
  })

  /**
   * `site` drawn, and how often each reader's chunk has been asked for since,
   * by the reader it is for. Timers are fake from here on. Both chunks land
   * first, unless the book's is to fail: the comic reader's module, fetched
   * while the timers are fake, can stall.
   */
  async function hovering({
    address,
    selector,
    layout,
  }: (typeof LINKS)[number]) {
    chunks.app.open()
    chunks.book.open()
    if (layout !== undefined) {
      localStorage.setItem('taiyaku.prefs.browse', JSON.stringify({ layout }))
    }
    const host = await at([address])
    const { LazyApp, LazyBookReader } = await import('../src/routeChunks')
    await LazyApp.load()
    if (!chunks.bookFails) await LazyBookReader.load()
    const comic = vi.spyOn(LazyApp, 'load')
    const book = vi.spyOn(LazyBookReader, 'load')
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    return {
      host,
      link: need<HTMLAnchorElement>(host, selector),
      asked: () => ({
        comic: comic.mock.calls.length,
        book: book.mock.calls.length,
      }),
    }
  }

  const pointer = (
    link: Element,
    type: string,
    init: PointerEventInit = {},
  ) => {
    act(() => {
      link.dispatchEvent(new PointerEvent(type, { bubbles: true, ...init }))
    })
  }
  const enter = (link: Element) => pointer(link, 'pointerover')
  const leave = (link: Element, to: Element = document.body) =>
    pointer(link, 'pointerout', { relatedTarget: to })
  const press = (link: Element, pointerType: string, button = 0) =>
    pointer(link, 'pointerdown', { pointerType, button })
  const wait = (ms: number) => {
    act(() => {
      vi.advanceTimersByTime(ms)
    })
  }
  const one = (comic: boolean) =>
    comic ? { comic: 1, book: 0 } : { comic: 0, book: 1 }
  const none = { comic: 0, book: 0 }

  it.each(LINKS)(
    'fetches nothing when the pointer leaves $link within 120 ms',
    async (site) => {
      const { link, asked } = await hovering(site)
      enter(link)
      wait(119)
      leave(link)
      wait(1000)
      expect(asked()).toEqual(none)
    },
  )

  it.each(LINKS)(
    'fetches its reader’s chunk once the pointer has rested on $link for 120 ms',
    async (site) => {
      const { link, asked } = await hovering(site)
      enter(link)
      wait(119)
      const early = asked()
      wait(1)
      const rested = asked()
      wait(1000)
      expect([early, rested, asked()]).toEqual([
        none,
        one(site.comic),
        one(site.comic),
      ])
    },
  )

  it('fetches at once as focus reaches the link within the dwell, and once', async () => {
    const { link, asked } = await hovering(LINKS[0])
    enter(link)
    wait(50)
    act(() => {
      link.focus()
    })
    const focused = asked()
    wait(1000)
    expect([focused, asked()]).toEqual([one(true), one(true)])
  })

  it('keeps a dwell running on one link as focus reaches another', async () => {
    const { host, link, asked } = await hovering(LINKS[0])
    enter(link)
    wait(50)
    act(() => {
      need<HTMLAnchorElement>(host, LINKS[1].selector).focus()
    })
    const focused = asked()
    wait(70)
    expect([focused, asked()]).toEqual([one(false), { comic: 1, book: 1 }])
  })

  it('keeps a dwell running on one link as the pointer leaves another', async () => {
    const { host, link, asked } = await hovering(LINKS[0])
    enter(link)
    wait(50)
    leave(need<HTMLAnchorElement>(host, LINKS[1].selector))
    wait(69)
    const early = asked()
    wait(1)
    expect([early, asked()]).toEqual([none, one(true)])
  })

  it('fetches at once as a press lands within the dwell, and the click opens the reader', async () => {
    const { host, link, asked } = await hovering(LINKS[0])
    enter(link)
    wait(30)
    press(link, 'mouse')
    const pressed = asked()
    wait(1000)
    vi.useRealTimers()
    await act(async () => {
      link.click()
    })
    await settleUntil('page 1', () => pages(host).length > 0, WAIT)
    expect([pressed, asked()]).toEqual([one(true), one(true)])
  })

  it('fetches only the second link’s reader when the pointer moves on within the dwell', async () => {
    const { host, link, asked } = await hovering(LINKS[0])
    const next = need<HTMLAnchorElement>(host, LINKS[1].selector)
    enter(link)
    wait(100)
    leave(link, next)
    wait(100)
    const moved = asked()
    wait(20)
    expect([moved, asked()]).toEqual([none, one(false)])
  })

  it.each([
    ['a touch', 'touch', 0],
    ['a pen', 'pen', 0],
    ['a mouse’s middle button', 'mouse', 1],
  ])(
    'fetches nothing from the press alone for %s, and a leave within the dwell fetches nothing',
    async (_, pointerType, button) => {
      const { link, asked } = await hovering(LINKS[0])
      enter(link)
      press(link, pointerType, button)
      const pressed = asked()
      wait(100)
      leave(link)
      wait(1000)
      expect([pressed, asked()]).toEqual([none, none])
    },
  )

  it.each([
    ['Ctrl', { ctrlKey: true }],
    ['Cmd', { metaKey: true }],
    ['Shift', { shiftKey: true }],
    ['Alt', { altKey: true }],
  ])(
    'fetches nothing from the press alone for a left mouse press with %s held, and a leave within the dwell fetches nothing',
    async (_, keys) => {
      const { link, asked } = await hovering(LINKS[0])
      enter(link)
      pointer(link, 'pointerdown', { pointerType: 'mouse', button: 0, ...keys })
      const pressed = asked()
      wait(100)
      leave(link)
      wait(1000)
      expect([pressed, asked()]).toEqual([none, none])
    },
  )

  // A browser that focuses a link at a press sends the focus straight after
  // the press's pointerdown, so these send both.
  it.each([
    [
      'a mouse with Ctrl held',
      { pointerType: 'mouse', button: 0, ctrlKey: true },
    ],
    ['a mouse’s middle button', { pointerType: 'mouse', button: 1 }],
    ['a pen', { pointerType: 'pen', button: 0 }],
  ])(
    'fetches at once and once as %s presses the link and focus follows, within the dwell',
    async (_, init) => {
      const { link, asked } = await hovering(LINKS[0])
      enter(link)
      wait(30)
      act(() => {
        link.dispatchEvent(
          new PointerEvent('pointerdown', { bubbles: true, ...init }),
        )
        link.focus()
      })
      const pressed = asked()
      wait(1000)
      expect([pressed, asked()]).toEqual([one(true), one(true)])
    },
  )

  it.each(LINKS)(
    'fetches at once and once as a plain left mouse press lands on $link within the dwell',
    async (site) => {
      const { link, asked } = await hovering(site)
      enter(link)
      wait(30)
      press(link, 'mouse')
      const pressed = asked()
      wait(1000)
      expect([pressed, asked()]).toEqual([one(site.comic), one(site.comic)])
    },
  )

  it('fetches nothing for a link drawn away under the pointer within the dwell', async () => {
    const { link, asked } = await hovering(LINKS[0])
    enter(link)
    wait(50)
    await act(async () => {
      void navigate?.('/series/7')
    })
    const gone = !link.isConnected
    wait(1000)
    expect([gone, asked()]).toEqual([true, none])
  })

  it('fetches a reader’s chunk for its route and for a tab’s address with no timer let run', async () => {
    const draw = await routes()
    const { preloadReaderForPath } = await import('../src/routeChunks')
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const host = mount(draw(['/read/v1']))
    preloadReaderForPath('/book/v2')
    // Back to real timers: what the fake ones held never runs.
    vi.useRealTimers()
    chunks.app.open()
    chunks.book.open()
    await settleUntil('page 1', () => pages(host).length > 0, WAIT)
    await settleUntil('the book’s chunk', () => chunks.bookAsked > 0, WAIT)
    expect([chunks.appAsked, chunks.bookAsked]).toEqual([1, 1])
  })

  it('opens the reader on a click once the fetch the dwell made failed', async () => {
    const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
    chunks.bookFails = true
    const { host, link } = await hovering(LINKS[3])
    enter(link)
    wait(120)
    vi.useRealTimers()
    await settleUntil('the failed fetch', () => chunks.bookAsked > 0, WAIT)
    await settle()
    chunks.bookFails = false
    await act(async () => {
      link.click()
    })
    await settleUntil(
      'the book',
      () => host.querySelector('[data-testid="book"]') !== null,
      WAIT,
    )
    expect([
      chunks.bookAsked,
      host.querySelector('[role="alert"]'),
      logged.mock.calls,
    ]).toEqual([2, null, []])
    logged.mockRestore()
  })
})

describe('ebook body warming from an ordinary reader link', () => {
  const ebook = volume(2, true)
  const missing = volume(3, true)
  missing.editions[0].missing = 1

  function pointer(
    link: Element,
    type = 'pointerover',
    pointerType = 'mouse',
    buttons = 0,
  ) {
    act(() => {
      link.dispatchEvent(
        new PointerEvent(type, { bubbles: true, pointerType, buttons }),
      )
    })
  }

  async function watchRequests(
    respond: typeof globalThis.fetch = () => new Promise<Response>(() => {}),
  ) {
    const cache = await import('../src/bookPreload')
    const fetch = vi.fn(respond)
    vi.stubGlobal('fetch', fetch)
    // Visibility changes wake the admin's feed independently of book warming.
    serveFeed({ ended: 0, libraries: [], jobs: [] })
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    return {
      requested: () => fetch.mock.calls.map(([url]) => url),
      stop: () => {
        cache.clearBookPreload()
        vi.useRealTimers()
      },
    }
  }

  const tick = (ms: number) => act(() => vi.advanceTimersByTime(ms))

  it.each([
    { address: '/', selector: '.grid', layout: 'grid' },
    { address: '/?q=ebook', selector: '.search-hits', layout: 'grid' },
    { address: '/series/7', selector: '.volumes', layout: 'grid' },
    { address: '/series/7', selector: 'table.editions', layout: 'table' },
  ])(
    'warms after 200 ms of continuous mouse hover in $selector ($address)',
    async ({ address, selector, layout }) => {
      localStorage.setItem('taiyaku.prefs.browse', JSON.stringify({ layout }))
      ports.grid.mockResolvedValue({ series: [], unfiled: [ebook] })
      ports.search.mockResolvedValue({
        series: [],
        unfiled: [ebook],
        query: 'ebook',
      })
      chunks.book.open()
      const host = await at([address])
      const link = need(host, `${selector} a[href="/book/v2"]`)
      const { requested, stop } = await watchRequests()
      try {
        pointer(link)
        await vi.dynamicImportSettled()
        expect(chunks.bookAsked).toBe(0)
        // The reader's chunk waits out the link's 120 ms dwell, the body 200.
        tick(120)
        await vi.dynamicImportSettled()
        expect(chunks.bookAsked).toBe(1)
        tick(79)
        expect(requested()).toEqual([])
        pointer(link, 'pointerout')
        tick(200)
        expect(requested()).toEqual([])
        pointer(link)
        tick(199)
        expect(requested()).toEqual([])
        tick(1)
        expect(requested()).toEqual(['/api/works/v2/book'])
      } finally {
        stop()
      }
    },
  )

  it('only warms from a mouse on a readable ebook title, and a press or click cancels it', async () => {
    localStorage.setItem(
      'taiyaku.prefs.browse',
      JSON.stringify({ panel: 'off' }),
    )
    ports.grid.mockResolvedValue({
      series: [],
      unfiled: [volume(9), ebook, missing],
    })
    chunks.app.open()
    chunks.book.open()
    const host = await at(['/'])
    const book = need<HTMLAnchorElement>(host, '.grid a[href="/book/v2"]')
    const { requested, stop } = await watchRequests()
    try {
      act(() => book.focus())
      pointer(book, 'pointerover', 'touch')
      tick(200)
      pointer(book, 'pointerout', 'touch')
      pointer(book, 'pointerover', 'pen')
      tick(200)
      pointer(book, 'pointerout', 'pen')
      pointer(book, 'pointerover', 'mouse', 1)
      tick(200)
      pointer(book, 'pointerout')
      pointer(need(host, '.grid a[href="/read/v9"]'))
      pointer(need(host, '.grid .tile-unreadable'))
      pointer(need(host, '.grid a[download]'))
      tick(200)
      expect(host.querySelector('.grid a[href="/book/v3"]')).toBeNull()
      expect(requested()).toEqual([])
      pointer(book)
      tick(199)
      pointer(book, 'pointerdown')
      tick(1)
      expect(requested()).toEqual([])
      pointer(book, 'pointerout')
      pointer(book)
      tick(199)
      act(() => {
        book.addEventListener('click', (event) => event.preventDefault(), {
          once: true,
        })
        book.dispatchEvent(
          new MouseEvent('click', {
            bubbles: true,
            cancelable: true,
            ctrlKey: true,
          }),
        )
      })
      tick(1)
      expect(requested()).toEqual([])
    } finally {
      stop()
    }
  })

  it('cancels on account changes and disposal, and only warms for an account that can stream', async () => {
    chunks.book.open()
    const entries = ['/series/7']
    const draw = await routes()
    const host = mount(draw(entries))
    await settle()
    await settle()
    const link = need(host, '.volumes a[href="/book/v2"]')
    const other = { ...ADMIN, who: { ...ADMIN.who, user_id: 2 } }
    const restricted = { ...other, who: { ...other.who, can_stream: false } }
    const { requested, stop } = await watchRequests()
    try {
      pointer(link)
      tick(199)
      rerender(draw(entries, other))
      tick(1)
      expect(requested()).toEqual([])
      pointer(link, 'pointerout')
      pointer(link)
      tick(199)
      rerender(draw(entries, restricted))
      tick(1)
      expect(requested()).toEqual([])
      pointer(link, 'pointerout')
      pointer(link)
      tick(200)
      expect(requested()).toEqual([])
      pointer(link, 'pointerout')
      rerender(draw(entries, other))
      expect(need(host, '.volumes a[href="/book/v2"]')).toBe(link)
      pointer(link)
      tick(199)
      rerender(null)
      tick(1)
      expect(requested()).toEqual([])
    } finally {
      stop()
    }
  })

  it.each([
    {
      situation: 'hides and stays hidden',
      initiallyHidden: false,
      finalHidden: true,
      notify: true,
    },
    {
      situation: 'hides and becomes visible again',
      initiallyHidden: false,
      finalHidden: false,
      notify: true,
    },
    {
      situation: 'hides before its visibility event',
      initiallyHidden: false,
      finalHidden: true,
      notify: false,
    },
    {
      situation: 'is already hidden when the pointer arrives',
      initiallyHidden: true,
      finalHidden: false,
      notify: false,
    },
  ])(
    'requires continuous visibility without a pointerout when the tab $situation',
    async ({ initiallyHidden, finalHidden, notify }) => {
      chunks.book.open()
      const host = await at(['/series/7'])
      const link = need(host, '.volumes a[href="/book/v2"]')
      const hidden = vi
        .spyOn(document, 'hidden', 'get')
        .mockReturnValue(initiallyHidden)
      const { requested, stop } = await watchRequests()
      const show = (visible: boolean) => {
        hidden.mockReturnValue(!visible)
        act(() => {
          document.dispatchEvent(new Event('visibilitychange'))
        })
      }
      try {
        pointer(link)
        tick(199)
        if (notify) show(false)
        if (notify && !finalHidden) show(true)
        else hidden.mockReturnValue(finalHidden)
        tick(1)
        expect(requested()).toEqual([])

        show(true)
        pointer(link, 'pointerout')
        pointer(link)
        show(true)
        tick(200)
        expect(requested()).toEqual(['/api/works/v2/book'])
      } finally {
        hidden.mockRestore()
        stop()
      }
    },
  )

  it('keeps only the latest hover even if the earlier link leaves late', async () => {
    ports.oneSeries.mockResolvedValue({
      series: { ...SEVEN_CARD, titles: [] },
      works: [ebook, volume(3, true)],
    })
    chunks.book.open()
    const host = await at(['/series/7'])
    const first = need(host, '.volumes a[href="/book/v2"]')
    const second = need(host, '.volumes a[href="/book/v3"]')
    const { requested, stop } = await watchRequests()
    try {
      pointer(first)
      tick(100)
      pointer(second)
      tick(100)
      expect(requested()).toEqual([])
      pointer(first, 'pointerout')
      tick(100)
      expect(requested()).toEqual(['/api/works/v3/book'])
    } finally {
      stop()
    }
  })

  it('drops hover intent at the synchronous foreground-401 invalidation fence', async () => {
    chunks.book.open()
    const [
      { Gate },
      { AppRoutes },
      { getJson, Unauthenticated },
      { subscribe },
    ] = await Promise.all([
      import('../src/Gate.tsx'),
      import('../src/Routes'),
      import('../src/api'),
      import('../src/reads'),
    ])
    vi.stubGlobal('fetch', async (url: RequestInfo | URL) =>
      Response.json(
        String(url) === '/api/auth/me'
          ? ADMIN.who
          : { proposals: [], counts: {}, entries: [] },
      ),
    )
    serveFeed({ ended: 0, libraries: [], jobs: [] })
    const host = mount(
      <Gate>
        <MemoryRouter initialEntries={['/series/7']}>
          <AppRoutes />
        </MemoryRouter>
      </Gate>,
    )
    await settle()
    await settle()
    const link = need(host, '.volumes a[href="/book/v2"]')
    const { requested, stop } = await watchRequests(async (url) =>
      url === '/api/library/status'
        ? new Response(null, { status: 401 })
        : new Promise<Response>(() => {}),
    )
    let linkAtInvalidation: boolean | undefined
    // Flush the deadline at read invalidation, before React can remove the link.
    const unsubscribe = subscribe('/api/library/series/7', () => {
      linkAtInvalidation = link.isConnected
      vi.advanceTimersByTime(1)
    })
    try {
      pointer(link)
      tick(199)
      await act(async () => {
        await expect(getJson('/api/library/status')).rejects.toBeInstanceOf(
          Unauthenticated,
        )
      })
      expect(linkAtInvalidation).toBe(true)
      expect(link.isConnected).toBe(false)
      expect(requested()).toEqual(['/api/library/status'])
    } finally {
      unsubscribe()
      stop()
    }
  })
})
