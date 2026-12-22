import { act } from 'react'
import {
  Link,
  MemoryRouter,
  Route,
  Routes,
  useLocation,
  useNavigate,
} from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import * as aboutApi from '../src/about'
import type { Me } from '../src/api'
import { useBrowsePrefs } from '../src/browseModule'
import * as curation from '../src/curation'
import { GateContext } from '../src/gate'
import { WAIT_DRAWN_AFTER_MS } from '../src/hooks'
import * as library from '../src/library'
import { Library } from '../src/Library.tsx'
import {
  gridRead,
  homeRead,
  LIBRARY_STATUS,
  OPEN_PROPOSALS,
} from '../src/pageReads'
import { Reveals } from '../src/pageSlot'
import { Proposals } from '../src/Proposals'
import { entryOf, invalidate } from '../src/reads'
import { askScanFeed, FEED_IDLE_MS } from '../src/scanFeed'
import { Series } from '../src/Series'
import { SIDEBAR_LAYOUT } from '../src/phoneLayout'
import { Shell } from '../src/Shell.tsx'
import {
  useFloatingSearch,
  useLibraryStatus,
  useStatusFailed,
} from '../src/shell'
import { ABOUT } from './support/about'
import { deferred, flush, land } from './support/async'
import { mount, rerender } from './support/mount'
import { serveFeed } from './support/scanFeed'
import { fakeStorage } from './support/storage'
import { topLevel } from './support/arrangement'

// `home`, `grid` and `oneSeries` for the tests that mount a page under the
// shell, so its View panel is the one a reader uses.
vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  oneSeries: vi.fn(),
  search: vi.fn(),
}))

// Only the one call. `INBOX_MIN_SCORE` and `inboxTotal` are pure and are what
// the assertions below read the request and the badge through, so mocking
// them would leave the test agreeing with itself about a threshold the app
// does not use.
vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: vi.fn(),
}))

// The build's label at the sidebar's foot asks for the build;
// `VersionLabel.test.tsx` owns what it draws.
vi.mock('../src/about', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/about')>()),
  about: vi.fn(),
}))

const who = (over: Partial<Me> = {}): Me => ({
  user_id: 1,
  admin: false,
  can_download: false,
  can_stream: false,
  can_stamp: false,
  ...over,
})

/** Mount and let the status load settle — two flushes, as `Library.test.tsx` explains. */
async function settle(ui: React.ReactNode, me?: Me): Promise<HTMLElement> {
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(
      <MemoryRouter>
        <GateContext.Provider
          value={me ? { who: me, signOut: () => {} } : undefined}
        >
          {ui}
        </GateContext.Provider>
      </MemoryRouter>,
    )
    await Promise.resolve()
    await Promise.resolve()
  })
  if (!host) throw new Error('nothing mounted')
  return host
}

/**
 * A child that reports what the context handed it.
 *
 * Declared inside a function rather than at module scope, which is where two
 * of this project's lint rules meet: `style/useComponentExportOnlyModules`
 * refuses an unexported component at module scope, and
 * `suspicious/noExportsInTest` refuses the export that would satisfy it — the
 * same trap `Gate.test.tsx`'s `probe()` documents.
 */
function reporter() {
  function Reporter() {
    const status = useLibraryStatus()
    return (
      <p data-testid="libraries">
        {status ? status.libraries.length : 'pending'}
      </p>
    )
  }
  return <Reporter />
}

/**
 * A child that reports `continueStrip` and `readingProgress` from
 * `BrowsePrefsContext`, as a reader that is neither the View panel nor the
 * page, so the assertion reads the provider's value directly.
 */
function prefsProbe() {
  function Probe() {
    const prefs = useBrowsePrefs()
    return (
      <>
        <p data-testid="reading-progress">{String(prefs.readingProgress)}</p>
        <p data-testid="continue-strip">{prefs.continueStrip}</p>
      </>
    )
  }
  return <Probe />
}

/**
 * A child that invalidates the open proposals count, on demand.
 *
 * Declared inside a function for `reporter()`'s reason — the two lint rules
 * its own comment names. This stands in for `Proposals.tsx`, which invalidates
 * it from its `reload`; what belongs here is that the *shell* answers it, and
 * `Proposals.test.tsx` owns the half where a decision makes the call.
 */
function recountProbe() {
  function Probe() {
    return (
      <button
        type="button"
        data-testid="recount"
        onClick={() => {
          void invalidate(OPEN_PROPOSALS)
        }}
      >
        recount
      </button>
    )
  }
  return <Probe />
}

/**
 * A child that invalidates the status, on demand.
 *
 * Declared inside a function for `reporter()`'s reason. This stands in for
 * `Libraries.tsx`, which invalidates it after every write;
 * `Libraries.shell.browser.test.tsx` owns the half where a made or removed
 * library does.
 */
function rereadProbe() {
  function Probe() {
    return (
      <button
        type="button"
        data-testid="reread"
        onClick={() => {
          void invalidate(LIBRARY_STATUS)
        }}
      >
        reread
      </button>
    )
  }
  return <Probe />
}

/** The one series the library page lists, and the series page draws. */
const ONE_SERIES: library.SeriesCard = {
  id: 7,
  title: 'A Series',
  works: 3,
  editions: 3,
  aligned: 1,
  added: 10,
  unread: 3,
  cover: '/api/works/a-series-v01/raw/pages/0/thumb?v=c0ffee-0-1',
}

/** The names the sidebar's libraries list draws, in its order. */
const sidebarLibraries = (host: HTMLElement) =>
  [...host.querySelectorAll('.sidebar-libraries a')].map((a) => a.textContent)

/**
 * A child that reports what a screen under the shell is told of the status:
 * whether its read failed with none kept, and how many libraries it names.
 * Declared inside a function for the reason `reporter()` gives.
 */
function failedProbe() {
  function Probe() {
    const failed = useStatusFailed()
    const status = useLibraryStatus()
    return (
      <p data-testid="status-failed">
        {JSON.stringify({
          failed,
          libraries: status?.libraries.length ?? null,
        })}
      </p>
    )
  }
  return <Probe />
}

/** Presses `rereadProbe()`'s button and lets the read it sets off land. */
async function reread(host: HTMLElement) {
  const button = host.querySelector<HTMLElement>('[data-testid="reread"]')
  if (!button) throw new Error('no reread control rendered')
  await act(async () => {
    button.click()
    await Promise.resolve()
    await Promise.resolve()
  })
}

/** The page's View panel, opened, failing if it did not open. */
function openView(host: HTMLElement): HTMLElement {
  const button = host.querySelector<HTMLButtonElement>(
    'main button.view-button',
  )
  const id = button?.getAttribute('aria-controls')
  const panel = id ? document.getElementById(id) : null
  if (!button || !panel) throw new Error('the page draws no View panel')
  if (panel.hidden) {
    act(() => {
      button.click()
    })
  }
  expect(button.getAttribute('aria-expanded')).toBe('true')
  expect(panel.hidden).toBe(false)
  return panel
}

/**
 * The control the View panel's `<label>` whose own text is `label` names:
 * a generated row's words sit in a `<span>` beside its control, and the
 * Cover size slider's label holds bare text and names its range by `for`.
 */
function controlLabelled(panel: HTMLElement, label: string): HTMLElement {
  const row = [...panel.querySelectorAll('label')].find(
    (l) => (l.querySelector('span') ?? l).textContent === label,
  )
  const control = row?.control
  if (!control) throw new Error(`no control labelled "${label}"`)
  return control
}

/** The checkbox in the open View panel labelled `label`. */
function checkboxLabelled(host: HTMLElement, label: string): HTMLInputElement {
  const box = controlLabelled(openView(host), label)
  if (!(box instanceof HTMLInputElement) || box.type !== 'checkbox') {
    throw new Error(`no checkbox labelled "${label}"`)
  }
  return box
}

/** The View panel's Reset. */
function resetIn(host: HTMLElement): HTMLButtonElement {
  const reset = [...openView(host).querySelectorAll('button')].find(
    (b) => b.textContent === 'Reset',
  )
  if (!reset) throw new Error('the View panel has no Reset button')
  return reset
}

/** Follows a link with `click()`: no pointer press and no focus move. */
async function follow(host: HTMLElement, selector: string) {
  const link = host.querySelector<HTMLAnchorElement>(selector)
  if (!link) throw new Error(`no ${selector}`)
  await act(async () => {
    link.click()
    await Promise.resolve()
    await Promise.resolve()
  })
}

/** ☰, found by the column it controls rather than by its icon. */
function menuButton(host: HTMLElement): HTMLButtonElement {
  const button = host.querySelector<HTMLButtonElement>(
    'button[aria-controls="library-menu"]',
  )
  if (!button) throw new Error('no menu button')
  return button
}

/** The sidebar column, by the id ☰ names. */
function menu(host: HTMLElement): HTMLElement {
  const column = host.querySelector<HTMLElement>('#library-menu')
  if (!column) throw new Error('nothing carries the id ☰ controls')
  return column
}

function openMenu(host: HTMLElement) {
  act(() => {
    menuButton(host).click()
  })
}

/**
 * A `matchMedia` for jsdom, which has none: one list whose `matches` the test
 * flips, calling its listeners the way a window resized out of the phone
 * layout would.
 */
function fakeMatchMedia() {
  const listeners = new Set<() => void>()
  const list = {
    matches: false,
    addEventListener: (_type: string, listener: () => void) => {
      listeners.add(listener)
    },
    removeEventListener: (_type: string, listener: () => void) => {
      listeners.delete(listener)
    },
  }
  const matchMedia = vi.fn((_query: string) => list)
  const widen = () => {
    list.matches = true
    for (const listener of listeners) listener()
  }
  return { matchMedia, widen }
}

describe('Shell', () => {
  beforeEach(() => {
    // Call records, not implementations — `asks for no count at all for a
    // reader` asserts on *not* having been called, and without this it reads
    // the admin mounts above it.
    vi.clearAllMocks()
    serveFeed({ ended: 0, libraries: [], jobs: [] })
    vi.mocked(aboutApi.about).mockResolvedValue(ABOUT)
    vi.mocked(library.status).mockResolvedValue({
      libraries: [{ id: 1, name: 'Manga', scanned: true }],
      arrangement: topLevel(1),
      restricted: false,
    })
    vi.mocked(curation.listProposals)
      .mockReset()
      .mockResolvedValue({
        proposals: [],
        counts: { 'edition-of': 5, 'same-series': 2 },
      })
    vi.mocked(library.home).mockResolvedValue({
      continuing: [],
      added: [],
      read: [],
    })
    vi.mocked(library.grid).mockResolvedValue({
      series: [ONE_SERIES],
      unfiled: [],
    })
    vi.mocked(library.oneSeries).mockResolvedValue({
      series: {
        ...ONE_SERIES,
        titles: [{ title: ONE_SERIES.title, kind: 'romaji', primary: true }],
      },
      works: [],
    })
    vi.mocked(library.search).mockResolvedValue({
      query: '',
      series: [],
      unfiled: [],
    })
  })

  afterEach(() => {
    vi.unstubAllGlobals()
    vi.useRealTimers()
  })

  it('fetches the status once and offers it to what it renders', async () => {
    const host = await settle(<Shell>{reporter()}</Shell>)
    expect(host.querySelector('[data-testid="libraries"]')?.textContent).toBe(
      '1',
    )
    expect(vi.mocked(library.status)).toHaveBeenCalledTimes(1)
  })

  it('offers the build’s label, More, then the theme switch at the foot of the sidebar', async () => {
    vi.stubGlobal('localStorage', fakeStorage())
    const host = await settle(<Shell>{null}</Shell>)
    const column = host.querySelector('.sidebar-column')
    const foot = column?.lastElementChild
    expect(foot?.classList.contains('sidebar-foot')).toBe(true)
    expect([...(foot?.children ?? [])].map((el) => el.className)).toEqual([
      'version-label',
      'account-menu',
      'theme-control',
    ])
    // More is a navigation landmark of its own; Theme is a setting, in none.
    expect(foot?.querySelector('.theme-control')?.closest('nav')).toBeNull()
    expect(
      column?.querySelectorAll('.theme-control input[type="radio"]'),
    ).toHaveLength(3)
  })

  /**
   * Spec F §3: the libraries list is every account's, not an admin's
   * preference. The status is what the server lets this account see, so the
   * shell hands all of it on, to a reader as to an admin.
   */
  it('hands the sidebar every library the status lists, to any account', async () => {
    vi.mocked(library.status).mockResolvedValue({
      libraries: [
        { id: 1, name: 'Manga', scanned: true },
        { id: 2, name: 'Comics', scanned: false },
      ],
      arrangement: topLevel(1, 2),
      restricted: false,
    })
    const host = await settle(<Shell>x</Shell>, who({ admin: false }))
    expect(
      [...host.querySelectorAll('.sidebar-libraries a')].map(
        (a) => a.textContent,
      ),
    ).toEqual(['Manga', 'Comics'])
  })

  /**
   * More's proposals link is admin-only, and `AccountMenu` only knows that
   * from its `admin` prop — `Sidebar.test.tsx` constructs `<AccountMenu>`
   * directly, so nothing there can pin that `Shell` threads the gate's
   * `admin` bit into it. Without this, a wrong value in that line would
   * leave every admin account seeing no link, silently.
   */
  it('gives More the account’s admin bit, so the proposals link follows it too', async () => {
    const asAdmin = await settle(
      <Shell>
        <p>x</p>
      </Shell>,
      who({ admin: true }),
    )
    expect(asAdmin.querySelector('a[href="/proposals"]')).not.toBeNull()

    const asReader = await settle(
      <Shell>
        <p>x</p>
      </Shell>,
      who({ admin: false }),
    )
    expect(asReader.querySelector('a[href="/proposals"]')).toBeNull()
  })

  /**
   * O94: the account screen is the one entry that follows no account's role,
   * and for anyone but an administrator More is the link to it (spec §1).
   * `Sidebar.test.tsx` pins it against the prop; this pins it through the
   * chrome a signed-in reader actually gets, with the gate's `admin` bit
   * false.
   */
  it('offers a signed-in reader the account screen, as More', async () => {
    const asReader = await settle(
      <Shell>
        <p>x</p>
      </Shell>,
      who({ admin: false }),
    )
    const more = asReader.querySelector('.sidebar-foot a[href="/account"]')
    expect(more?.textContent).toBe('More')
    expect(more?.hasAttribute('aria-expanded')).toBe(false)
  })

  /**
   * The count itself. `Sidebar.test.tsx` pins that a number handed to
   * `AccountMenu` is drawn; nothing there can pin that `Shell` fetches one, or
   * *which* one — deleting this effect leaves every sidebar test green and
   * every deployment with a bare `Proposals` entry.
   *
   * The two kind counts differ (5 and 2), so `7` cannot come from either one
   * alone, and the request's own filter is asserted: a count taken at no
   * threshold, or across every state, is a badge that disagrees with the
   * screen it links to.
   */
  it('reads the open count for an admin, at the threshold the inbox opens at', async () => {
    const host = await settle(
      <Shell>
        <p>x</p>
      </Shell>,
      who({ admin: true }),
    )
    expect(vi.mocked(curation.listProposals)).toHaveBeenCalledWith({
      state: 'open',
      min_score: curation.INBOX_MIN_SCORE,
    })
    expect(host.querySelector('a[href="/proposals"] .count')?.textContent).toBe(
      '7',
    )
    expect(host.querySelector('.account-button .count')?.textContent).toBe('7')
  })

  it('re-reads the count when a screen under it says a write moved the inbox', async () => {
    // `Shell` fetches once on mount; the inbox screen re-reads its own list
    // after every accept and dismiss, and without this seam the badge sits at
    // the mount's number beside a header that has moved. The second answer
    // differs from the first so "it asked again" and "it drew the first
    // answer twice" are distinguishable.
    vi.mocked(curation.listProposals)
      .mockResolvedValueOnce({
        proposals: [],
        counts: { 'edition-of': 5, 'same-series': 2 },
      })
      .mockResolvedValue({ proposals: [], counts: { 'edition-of': 4 } })

    const host = await settle(
      <Shell>{recountProbe()}</Shell>,
      who({ admin: true }),
    )
    expect(host.querySelector('a[href="/proposals"] .count')?.textContent).toBe(
      '7',
    )

    const button = host.querySelector<HTMLElement>('[data-testid="recount"]')
    if (!button) throw new Error('no recount control rendered')
    await act(async () => {
      button.click()
      await Promise.resolve()
      await Promise.resolve()
    })

    expect(vi.mocked(curation.listProposals)).toHaveBeenCalledTimes(2)
    expect(host.querySelector('a[href="/proposals"] .count')?.textContent).toBe(
      '4',
    )
  })

  it('refreshes open count without a click', async () => {
    vi.useFakeTimers()
    const feed = serveFeed({ ended: 0, libraries: [], jobs: [] })
    const answers = vi.mocked(curation.listProposals)
    const stale = deferred<curation.Inbox>()
    let thresholdCount = Promise.resolve<curation.Inbox>({
      proposals: [],
      counts: { 'edition-of': 7 },
    })
    answers.mockImplementation(({ min_score } = {}) =>
      min_score === 0
        ? Promise.resolve({ proposals: [], counts: { 'edition-of': 12 } })
        : thresholdCount,
    )
    const host = await settle(
      <Shell>
        <Proposals />
      </Shell>,
      who({ admin: true }),
    )
    const badge = () =>
      host.querySelector('.account-button .count')?.textContent
    expect(badge()).toBe('7')
    await flush(() =>
      host.querySelector<HTMLInputElement>('.weak-check input')?.click(),
    )
    expect(host.querySelector('h1')?.textContent).toContain('12 open')

    thresholdCount = stale.promise
    feed.answer({ ended: 1, libraries: [], jobs: [] })
    await act(async () => vi.advanceTimersByTimeAsync(FEED_IDLE_MS))

    thresholdCount = Promise.resolve({
      proposals: [],
      counts: { 'edition-of': 4 },
    })
    feed.answer({ ended: 2, libraries: [], jobs: [] })
    await act(async () => vi.advanceTimersByTimeAsync(FEED_IDLE_MS))
    expect(badge()).toBe('4')
    expect(feed.polls()).toBe(3)
    expect(host.querySelector('h1')?.textContent).toContain('12 open')

    await flush(() =>
      stale.resolve({ proposals: [], counts: { 'edition-of': 9 } }),
    )
    expect(badge()).toBe('4')

    const failed = deferred<curation.Inbox>()
    thresholdCount = failed.promise
    feed.answer({ ended: 3, libraries: [], jobs: [] })
    await act(async () => vi.advanceTimersByTimeAsync(FEED_IDLE_MS))
    await flush(() => failed.reject(new Error('badge read failed')))
    expect(badge()).toBe('4')
    expect(host.querySelector('[role="alert"]')).toBeNull()
  })

  it('reconciles badge on entry', async () => {
    const host = await settle(
      <Shell>
        <Routes>
          <Route path="/" element={<Link to="/proposals">Open inbox</Link>} />
          <Route path="/proposals" element={<Proposals />} />
        </Routes>
      </Shell>,
      who({ admin: true }),
    )
    const badge = () =>
      host.querySelector('.account-button .count')?.textContent
    expect(badge()).toBe('7')

    const reread = deferred<curation.Inbox>()
    const callsBefore = vi.mocked(curation.listProposals).mock.calls.length
    vi.mocked(curation.listProposals).mockReturnValueOnce(reread.promise)

    await flush(() => host.querySelector<HTMLAnchorElement>('main a')?.click())
    expect(vi.mocked(curation.listProposals)).toHaveBeenCalledTimes(
      callsBefore + 1,
    )
    // Frame 1 renders from Shell's warm OPEN_PROPOSALS cache with no Loading… flash.
    expect(host.querySelector('h1')?.textContent).toContain('7 open')
    expect(badge()).toBe('7')
    expect(host.querySelector('main [role="status"]')).toBeNull()

    await flush(() =>
      reread.resolve({
        proposals: [],
        counts: { 'edition-of': 4 },
      }),
    )
    expect(host.querySelector('h1')?.textContent).toContain('4 open')
    expect(badge()).toBe('4')
  })

  it('asks for no count at all for a reader, who has no inbox to count', async () => {
    const feed = serveFeed({ ended: 0, libraries: [] })
    await settle(
      <Shell>
        <p>x</p>
      </Shell>,
      who({ admin: false }),
    )
    expect(vi.mocked(curation.listProposals)).not.toHaveBeenCalled()
    await act(async () => {
      await askScanFeed()
    })
    expect(feed.polls()).toBe(0)
  })

  it('does not request proposals when a reader opens the inbox URL', async () => {
    const host = await settle(
      <Shell>
        <Proposals />
      </Shell>,
      who({ admin: false }),
    )
    expect(vi.mocked(curation.listProposals)).not.toHaveBeenCalled()
    expect(host.querySelector('[role="alert"]')?.textContent).toMatch(
      /administrator/,
    )
  })

  /**
   * The badge is an ornament and its failure is not the reader's problem —
   * but "swallowed" must mean *the link still works*, not "the shell throws
   * an alert over every screen in the library". The status fetch beside it
   * does report, and the two are deliberately different; this is the test
   * that says which is which.
   */
  it('keeps the proposals link and stays quiet when the count cannot be read', async () => {
    vi.mocked(curation.listProposals).mockRejectedValue(
      new Error('/api/library/proposals: 500'),
    )
    const host = await settle(
      <Shell>
        <p>x</p>
      </Shell>,
      who({ admin: true }),
    )
    expect(host.querySelector('a[href="/proposals"]')).not.toBeNull()
    expect(host.querySelector('a[href="/proposals"] .count')).toBeNull()
    expect(host.querySelector('[role="alert"]')).toBeNull()
  })

  /**
   * Pins `gate.ts`'s fail-safe default at the one place it can actually be
   * seen: `useGate()`'s doc comment says "Getting `undefined` therefore has
   * to be safe, and the safe reading is 'no account known', never 'an
   * admin'." `Shell.tsx` reads that as `useGate()?.who.admin ?? false`, and
   * this is the only test in this file that mounts with no gate above it
   * *and* looks at the admin-only entries: the proposals tests above always
   * mount with a provider present, and none of this file's other no-provider
   * tests looks at an admin entry.
   *
   * The reporter child proves the status landed, and the sidebar draws its
   * library, before the admin assertions run — so an absent entry below can
   * only be the `?? false` default, not a sidebar that never drew. More is
   * then the plain link to the account screen, which every account gets.
   */
  it('draws no admin entries where no gate sits above it', async () => {
    const host = await settle(<Shell>{reporter()}</Shell>)
    expect(host.querySelector('[data-testid="libraries"]')?.textContent).toBe(
      '1',
    )
    expect(host.querySelector('.sidebar-libraries a')?.textContent).toBe(
      'Manga',
    )
    expect(host.querySelector('a[href="/proposals"]')).toBeNull()
    expect(host.querySelector('a[href="/config"]')).toBeNull()
    expect(host.querySelector('button.account-button')).toBeNull()
    expect(
      host.querySelector('.sidebar-foot a[href="/account"]')?.textContent,
    ).toBe('More')
  })

  it('says so when the status cannot be read, rather than drawing an empty sidebar in silence', async () => {
    vi.mocked(library.status).mockRejectedValue(
      new Error('/api/library/status: 500'),
    )
    const host = await settle(
      <Shell>
        <p>x</p>
      </Shell>,
    )
    expect(host.querySelector('[role="alert"]')?.textContent).toContain('500')
  })

  /**
   * The shell says the status's failure through `message.ts`'s `messageOf`,
   * and every other test in this file that fails the read rejects with a
   * real `Error`, so its `String(err)` half runs here and nowhere else on
   * this screen. A `fetch` rejection is not always an `Error`: a request
   * `AbortController` cancels, or a mock in another test, can reject with
   * anything at all, and this is what the reader sees when it does.
   */
  it('stringifies a rejection that is not an Error, rather than losing it', async () => {
    vi.mocked(library.status).mockRejectedValue('offline')
    const host = await settle(
      <Shell>
        <p>x</p>
      </Shell>,
    )
    expect(host.querySelector('[role="alert"]')?.textContent).toBe('offline')
  })

  /**
   * O200: `Shell` reads the status once on mount, and Configuration →
   * Libraries makes and removes libraries under the sidebar that lists them.
   * The second answer differs from the first, so "it asked again" and "it
   * drew the first answer twice" are told apart.
   */
  it('re-reads the status when a write under it invalidates it', async () => {
    vi.mocked(library.status)
      .mockResolvedValueOnce({
        libraries: [{ id: 1, name: 'Manga', scanned: true }],
        arrangement: topLevel(1),
        restricted: false,
      })
      .mockResolvedValue({
        libraries: [{ id: 2, name: 'Comics', scanned: false }],
        arrangement: topLevel(2),
        restricted: false,
      })
    const host = await settle(<Shell>{rereadProbe()}</Shell>)
    expect(sidebarLibraries(host)).toEqual(['Manga'])

    await reread(host)

    expect(vi.mocked(library.status)).toHaveBeenCalledTimes(2)
    expect(sidebarLibraries(host)).toEqual(['Comics'])
  })

  /**
   * Reads need not answer in order. A re-read asked for while the first read
   * is still out answers for the store as it is since the write, so the first
   * read's answer, landing after it, is the older one and is dropped.
   */
  it('keeps a re-read when the read before it answers after it', async () => {
    const first = deferred<library.LibraryStatus>()
    const second = deferred<library.LibraryStatus>()
    vi.mocked(library.status)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(second.promise)
    const host = await settle(<Shell>{rereadProbe()}</Shell>)
    await reread(host)
    expect(vi.mocked(library.status)).toHaveBeenCalledTimes(2)

    await flush(() =>
      second.resolve({
        libraries: [{ id: 2, name: 'Comics', scanned: true }],
        arrangement: topLevel(2),
        restricted: false,
      }),
    )
    expect(sidebarLibraries(host)).toEqual(['Comics'])
    await flush(() =>
      first.resolve({
        libraries: [{ id: 1, name: 'Manga', scanned: true }],
        arrangement: topLevel(1),
        restricted: false,
      }),
    )
    expect(sidebarLibraries(host)).toEqual(['Comics'])
  })

  /** The same, for an older read that fails after the re-read has landed. */
  it('keeps a re-read when the read before it fails after it', async () => {
    const first = deferred<library.LibraryStatus>()
    const second = deferred<library.LibraryStatus>()
    vi.mocked(library.status)
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(second.promise)
    const host = await settle(<Shell>{rereadProbe()}</Shell>)
    await reread(host)
    expect(vi.mocked(library.status)).toHaveBeenCalledTimes(2)

    await flush(() =>
      second.resolve({
        libraries: [{ id: 2, name: 'Comics', scanned: true }],
        arrangement: topLevel(2),
        restricted: false,
      }),
    )
    await flush(() => first.reject(new Error('/api/library/status: 500')))
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(sidebarLibraries(host)).toEqual(['Comics'])
  })

  /**
   * A re-read that fails says so as the first read's failure does. The
   * libraries already drawn stay: the failure is drawn beside them, and the
   * links still lead somewhere the server will answer for.
   */
  it('says so when a re-read fails, and keeps the libraries it last read', async () => {
    vi.mocked(library.status)
      .mockResolvedValueOnce({
        libraries: [{ id: 1, name: 'Manga', scanned: true }],
        arrangement: topLevel(1),
        restricted: false,
      })
      .mockRejectedValue(new Error('/api/library/status: 500'))
    const host = await settle(<Shell>{rereadProbe()}</Shell>)
    expect(host.querySelector('[role="alert"]')).toBeNull()

    await reread(host)

    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      '/api/library/status: 500',
    )
    expect(sidebarLibraries(host)).toEqual(['Manga'])
  })

  /**
   * A screen waiting on the status (the Library view, before it offers its
   * search box) must hear that the read failed, since nothing else will
   * answer it; once a status is kept, a failed re-read leaves it drawn.
   */
  it('tells the screens under it that the status read failed only while no status is kept', async () => {
    const first = deferred<library.LibraryStatus>()
    vi.mocked(library.status)
      .mockReturnValueOnce(first.promise)
      .mockResolvedValueOnce({
        libraries: [{ id: 1, name: 'Manga', scanned: true }],
        arrangement: topLevel(1),
        restricted: false,
      })
      .mockRejectedValueOnce(new Error('/api/library/status: 500'))
    const told = (host: HTMLElement) =>
      JSON.parse(
        host.querySelector('[data-testid="status-failed"]')?.textContent ??
          'null',
      )
    const host = await settle(
      <Shell>
        {failedProbe()}
        {rereadProbe()}
      </Shell>,
    )
    // In flight is not failed: a screen waiting on the status keeps waiting.
    expect(told(host)).toEqual({ failed: false, libraries: null })
    await flush(() => first.reject(new Error('/api/library/status: 500')))
    await flush()
    expect(told(host)).toEqual({ failed: true, libraries: null })
    await reread(host)
    expect(told(host)).toEqual({ failed: false, libraries: 1 })
    await reread(host)
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      '/api/library/status: 500',
    )
    expect(told(host)).toEqual({ failed: false, libraries: 1 })
  })

  /**
   * Spec O285 item 10: a stored `density` carries over to a size once, a
   * stored `coverSize` wins over it, and one off the scale is drawn at its
   * nearest position but saved as it was. Seeded through storage rather
   * than through a View panel's control, because this is about what `Shell`
   * draws from a stored preference on first mount and what its first save
   * leaves behind, not about the panel that writes one.
   */
  it.each([
    ['a stored compact density', { density: 'compact' }, '104', 104],
    ['a stored comfortable density', { density: 'comfortable' }, '144', 144],
    ['nothing stored', undefined, '144', 144],
    ['a stored size', { coverSize: 200 }, '200', 200],
    [
      'a stored size beside a density',
      { coverSize: 200, density: 'compact' },
      '200',
      200,
    ],
    ['a stored size off the scale', { coverSize: 151 }, '152', 151],
  ] as const)(
    'draws the covers from %s, and saves their size with no density',
    async (_, stored, drawn, saved) => {
      const s = fakeStorage()
      if (stored) s.setItem('taiyaku.prefs.browse', JSON.stringify(stored))
      vi.stubGlobal('localStorage', s)
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      const root = host.querySelector<HTMLElement>('.library')
      expect(root?.dataset.coverSize).toBe(drawn)
      const slice = JSON.parse(s.getItem('taiyaku.prefs.browse') ?? 'null')
      expect(slice).toMatchObject({ coverSize: saved })
      expect(slice).not.toHaveProperty('density')
    },
  )

  /**
   * `module.ts`'s `sliceReset` doc: `resetPrefs` alone satisfies "reload,
   * confirm it persisted" and silently fails "change a setting, confirm it
   * takes effect" — the in-memory half alone is the mirror failure, a reload
   * resurrecting the old value. Neither half proves the other, so this pins
   * the one `ViewMenu.test.tsx` cannot: `resetPrefs(browseModule.id)`
   * actually clearing `localStorage`, not just `reset()`'s in-memory
   * `sliceReset` making the panel agree with itself. The strip is the
   * library page's, so it is that page's View that changes and resets it.
   *
   * A fresh `mount()` is what stands in for a reload — a second render of the
   * same instance would only re-read the state already in memory, which is
   * exactly the half this test must not credit.
   */
  it('reset clears storage, so a fresh mount does not resurrect the changed value', async () => {
    vi.stubGlobal('localStorage', fakeStorage())

    const before = await settle(
      <Shell>
        <Library />
      </Shell>,
    )
    const stripBefore = checkboxLabelled(before, 'Reading progress')
    expect(stripBefore.checked).toBe(true)
    act(() => {
      stripBefore.click()
    })
    expect(stripBefore.checked).toBe(false)

    const resetButton = resetIn(before)
    act(() => {
      resetButton.click()
    })
    before.remove()

    // A fresh mount, standing in for a reload: `loadPrefs` reads whatever
    // `resetPrefs` left in storage, not the map still sitting in the first
    // instance's memory.
    const after = await settle(
      <Shell>
        <Library />
      </Shell>,
    )
    expect(checkboxLabelled(after, 'Reading progress').checked).toBe(true)
  })

  /**
   * `BrowsePrefsContext.Provider` is the one wire from `Shell`'s own `prefs`
   * state to every browse screen mounted below it. This pins that the value
   * handed to `value={…}` is `prefs` itself rather than some constant that
   * merely has the right shape. `module.ts`'s `sliceReset` doc names the test
   * outright: "change a setting, confirm it takes effect" — written here at
   * the `Shell` level, through a probe that reads the context the way a real
   * screen (`Series`, `SeriesGrid`'s caller) would, beside the library page
   * whose View makes the change.
   */
  it('threads a changed preference from the library page’s View to whatever reads the context below it', async () => {
    const host = await settle(
      <Shell>
        <Library />
        {prefsProbe()}
      </Shell>,
    )
    expect(
      host.querySelector('[data-testid="reading-progress"]')?.textContent,
    ).toBe('true')

    const strip = checkboxLabelled(host, 'Reading progress')
    expect(strip.checked).toBe(true)
    act(() => {
      strip.click()
    })

    expect(
      host.querySelector('[data-testid="reading-progress"]')?.textContent,
    ).toBe('false')
  })

  it('threads and keeps a Continue strip choice made in the library page’s View', async () => {
    const storage = fakeStorage()
    vi.stubGlobal('localStorage', storage)
    const host = await settle(
      <Shell>
        <Library />
        {prefsProbe()}
      </Shell>,
    )
    const strip = () =>
      host.querySelector('[data-testid="continue-strip"]')?.textContent
    expect(strip()).toBe('progress')
    const choice = controlLabelled(
      openView(host),
      'Continue strip',
    ) as HTMLSelectElement
    act(() => {
      choice.value = 'off'
      choice.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(strip()).toBe('off')
    expect(
      JSON.parse(storage.getItem('taiyaku.prefs.browse') ?? '{}').continueStrip,
    ).toBe('off')
    host.remove()

    const after = await settle(
      <Shell>
        <Library />
        {prefsProbe()}
      </Shell>,
    )
    expect(
      after.querySelector('[data-testid="continue-strip"]')?.textContent,
    ).toBe('off')
  })

  /**
   * The reset test above pins the mirror case — that a reload does *not*
   * resurrect a value nothing ever stored — which a deleted `persistPrefs`
   * call satisfies for free, since with nothing ever written a fresh mount
   * reads defaults either way. This is the direction that deletion breaks: a
   * preference the reader *changed* has to still be there after a reload. A
   * fresh `mount()` stands in for the reload, same as the reset test's
   * `before`/`after` pair.
   */
  it('a changed preference survives a reload, not just a reset', async () => {
    vi.stubGlobal('localStorage', fakeStorage())

    const before = await settle(
      <Shell>
        <Library />
      </Shell>,
    )
    const stripBefore = checkboxLabelled(before, 'Reading progress')
    expect(stripBefore.checked).toBe(true)
    act(() => {
      stripBefore.click()
    })
    expect(stripBefore.checked).toBe(false)
    before.remove()

    // A fresh mount, standing in for a reload: `loadPrefs` reads whatever
    // `usePrefsMap`'s persist effect actually wrote, not the map still
    // sitting in the first instance's memory.
    const after = await settle(
      <Shell>
        <Library />
      </Shell>,
    )
    expect(checkboxLabelled(after, 'Reading progress').checked).toBe(false)
  })

  /**
   * Spec §2: Reset restores every browse preference from either page. The
   * library page's View does not show the series page's four (Layout,
   * Edition selector, Panel, Always show aligned), so a Reset that restored
   * only what its panel shows would leave them as they were. Continue strip
   * and Reading progress are stored non-default too, to see Reset restore the
   * library page's own rows.
   */
  it('restores the series page’s four as well on a Reset from the library page', async () => {
    const s = fakeStorage()
    s.setItem(
      'taiyaku.prefs.browse',
      JSON.stringify({
        layout: 'table',
        editionSelector: false,
        panel: 'off',
        coverSize: 104,
        continueStrip: 'off',
        readingProgress: false,
        alwaysShowAligned: true,
        backFromReading: 'whereYouCameFrom',
      }),
    )
    vi.stubGlobal('localStorage', s)
    let host: HTMLElement | undefined
    await act(async () => {
      host = mount(
        <MemoryRouter initialEntries={['/series/7']}>
          <Shell>
            <Routes>
              <Route path="/" element={<Library />} />
              <Route path="/series/:id" element={<Series />} />
            </Routes>
          </Shell>
        </MemoryRouter>,
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    if (!host) throw new Error('nothing mounted')
    const seriesView = (at: HTMLElement) => {
      const panel = openView(at)
      return {
        layout: (controlLabelled(panel, 'Layout') as HTMLSelectElement).value,
        editionSelector: (
          controlLabelled(panel, 'Edition selector') as HTMLInputElement
        ).checked,
        panel: (controlLabelled(panel, 'Panel') as HTMLSelectElement).value,
        alwaysShowAligned: (
          controlLabelled(panel, 'Always show aligned') as HTMLInputElement
        ).checked,
      }
    }
    expect(seriesView(host)).toEqual({
      layout: 'table',
      editionSelector: false,
      panel: 'off',
      alwaysShowAligned: true,
    })

    /** The Cover size slider's position and the size its output says. */
    const coverSize = (panel: HTMLElement) => {
      const range = controlLabelled(panel, 'Cover size') as HTMLInputElement
      const output = [...panel.querySelectorAll('output')].find(
        (o) => o.getAttribute('for') === range.id,
      )
      return [range.value, output?.textContent]
    }
    const backFromReading = (panel: HTMLElement) =>
      (controlLabelled(panel, 'Back from reading') as HTMLSelectElement).value

    await follow(host, '.sidebar-heading a[href="/"]')
    expect(checkboxLabelled(host, 'Reading progress').checked).toBe(false)
    expect(
      (controlLabelled(openView(host), 'Continue strip') as HTMLSelectElement)
        .value,
    ).toBe('off')
    expect(coverSize(openView(host))).toEqual(['8', '104 px'])
    expect(backFromReading(openView(host))).toBe('whereYouCameFrom')
    const reset = resetIn(host)
    act(() => {
      reset.click()
    })
    const libraryView = openView(host)
    expect(
      (controlLabelled(libraryView, 'Reading progress') as HTMLInputElement)
        .checked,
    ).toBe(true)
    expect(
      (controlLabelled(libraryView, 'Continue strip') as HTMLSelectElement)
        .value,
    ).toBe('progress')
    expect(coverSize(libraryView)).toEqual(['48', '144 px'])
    expect(backFromReading(libraryView)).toBe('seriesPage')

    await follow(host, 'main a[href="/series/7"]')
    expect(seriesView(host)).toEqual({
      layout: 'grid',
      editionSelector: true,
      panel: 'button',
      alwaysShowAligned: false,
    })
  })

  describe('a group’s name in the sidebar', () => {
    beforeEach(() => {
      vi.mocked(library.status).mockResolvedValue({
        libraries: [
          { id: 1, name: 'Manga', scanned: true },
          { id: 2, name: 'Raw', scanned: true },
        ],
        arrangement: [
          { kind: 'group', id: 7, name: 'Shelf', libraries: [1, 2] },
        ],
        restricted: false,
      })
    })

    /** The shell at `path`, its status read. */
    async function shellAt(path: string): Promise<HTMLElement> {
      let host: HTMLElement | undefined
      await act(async () => {
        host = mount(
          <MemoryRouter initialEntries={[path]}>
            <GateContext.Provider value={{ who: who(), signOut: () => {} }}>
              <Shell>
                <p>x</p>
              </Shell>
            </GateContext.Provider>
          </MemoryRouter>,
        )
        await Promise.resolve()
        await Promise.resolve()
      })
      if (!host) throw new Error('nothing mounted')
      return host
    }
    const shelf = (host: HTMLElement) => {
      const link = host.querySelector<HTMLAnchorElement>(
        'nav h3 a[href="/?group=7"]',
      )
      if (!link) throw new Error('no link to the group')
      return link
    }
    const groupCalls = (read: typeof library.grid | typeof library.home) =>
      vi
        .mocked(read)
        .mock.calls.filter(
          ([narrow]) => narrow !== undefined && 'group' in narrow,
        )

    it('reads the group’s page before following it', async () => {
      const host = await shellAt('/')
      expect([
        gridRead({ group: 7 }).address,
        homeRead({ group: 7 }).address,
      ]).toEqual(['/api/library/series?group=7', '/api/library/home?group=7'])
      expect(entryOf(gridRead({ group: 7 }))).toBeUndefined()
      await flush(() => shelf(host).click())
      await land()
      expect(groupCalls(library.grid)).toEqual([
        [{ group: 7 }, expect.any(Function)],
      ])
      expect(groupCalls(library.home)).toEqual([
        [{ group: 7 }, expect.any(Function)],
      ])
      expect(entryOf(gridRead({ group: 7 }))?.answer).toEqual({
        series: [ONE_SERIES],
        unfiled: [],
      })
      expect(entryOf(homeRead({ group: 7 }))?.answer).toBeDefined()
    })

    it('reads nothing from the group’s own page', async () => {
      const host = await shellAt('/?group=7')
      expect(entryOf(gridRead({ group: 7 }))).toBeUndefined()
      await flush(() => shelf(host).click())
      await land()
      expect(groupCalls(library.grid)).toEqual([])
      expect(groupCalls(library.home)).toEqual([])
    })
  })

  /**
   * The drawer — spec 2026-09-17 §7.1. jsdom lays nothing out, so this pins
   * the state and the attributes; `Shell.browser.test.tsx` measures what a
   * browser does with them: where Tab can go, whether the page scrolls
   * behind the drawer, where the column sits.
   */
  describe('the menu in the phone layout', () => {
    it('draws ☰ closed, naming the column it opens, with nothing inert', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      const button = menuButton(host)
      expect(button.getAttribute('aria-label')).toBe('Menu')
      expect(button.getAttribute('aria-expanded')).toBe('false')
      expect(menu(host).classList.contains('sidebar-column')).toBe(true)
      expect(menu(host).hasAttribute('role')).toBe(false)
      expect(menu(host).hasAttribute('aria-modal')).toBe(false)
      expect(host.querySelector('.phone-bar')?.hasAttribute('inert')).toBe(
        false,
      )
      expect(host.querySelector('main')?.hasAttribute('inert')).toBe(false)
      expect(host.querySelector('.scrim')).toBeNull()
    })

    it('opens the column as a modal dialog and makes what is behind it inert', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      openMenu(host)
      expect(menuButton(host).getAttribute('aria-expanded')).toBe('true')
      const column = menu(host)
      expect(column.getAttribute('role')).toBe('dialog')
      expect(column.getAttribute('aria-modal')).toBe('true')
      expect(column.getAttribute('aria-label')).toBe('Menu')
      expect(column.hasAttribute('inert')).toBe(false)
      expect(host.querySelector('.phone-bar')?.hasAttribute('inert')).toBe(true)
      expect(host.querySelector('main')?.hasAttribute('inert')).toBe(true)
      expect(
        host.querySelector('.library')?.classList.contains('menu-open'),
      ).toBe(true)
    })

    it('takes focus to the Libraries heading’s link, not the wordmark’s above it, and gives it back to ☰ on Escape', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      openMenu(host)
      const focused = document.activeElement
      expect([
        focused === menu(host).querySelector('.sidebar-heading a'),
        focused?.textContent,
        focused?.getAttribute('aria-label'),
      ]).toEqual([true, 'Libraries', null])
      act(() => {
        document.dispatchEvent(
          new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
        )
      })
      expect(menuButton(host).getAttribute('aria-expanded')).toBe('false')
      expect(document.activeElement).toBe(menuButton(host))
    })

    it('closes from the Close button inside it, and gives focus back to ☰', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      openMenu(host)
      const close =
        menu(host).querySelector<HTMLButtonElement>('button.menu-close')
      expect(close?.getAttribute('aria-label')).toBe('Close menu')
      act(() => {
        close?.click()
      })
      expect(menuButton(host).getAttribute('aria-expanded')).toBe('false')
      expect(document.activeElement).toBe(menuButton(host))
    })

    it('closes on a tap on the page behind it', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      openMenu(host)
      const scrim = host.querySelector<HTMLButtonElement>('.scrim')
      expect(scrim?.getAttribute('aria-label')).toBe('Close menu')
      act(() => {
        scrim?.click()
      })
      expect(menuButton(host).getAttribute('aria-expanded')).toBe('false')
      expect(host.querySelector('.scrim')).toBeNull()
    })

    it('closes when a link in it is followed', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      openMenu(host)
      const manga = menu(host).querySelector<HTMLAnchorElement>(
        'a[href="/?library=1"]',
      )
      if (!manga) throw new Error('no library link in the menu')
      await act(async () => {
        manga.click()
      })
      expect(menuButton(host).getAttribute('aria-expanded')).toBe('false')
    })

    it.each(['Escape', 'the current link'])(
      'lets %s cancel a pending switch whose feedback is inside the modal drawer',
      async (cancelWith) => {
        const grid = deferred<library.Grid>()
        vi.mocked(library.grid).mockReturnValue(grid.promise)
        const host = await settle(
          <Shell>
            <p>Source page</p>
          </Shell>,
        )
        openMenu(host)
        const column = menu(host)
        const destination = column.querySelector<HTMLAnchorElement>(
          'a[href="/?library=1"]',
        )!
        const current = column.querySelector<HTMLAnchorElement>(
          'nav a[aria-current="page"]',
        )!
        await flush(() => destination.click())
        expect(destination.getAttribute('aria-busy')).toBe('true')
        await act(async () => {
          await new Promise((resolve) =>
            setTimeout(resolve, WAIT_DRAWN_AFTER_MS),
          )
        })
        expect(column.querySelector('[role="status"]')?.textContent).toBe(
          'Loading…',
        )
        await flush(() => {
          if (cancelWith === 'Escape') {
            document.dispatchEvent(
              new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
            )
          } else current.click()
        })
        expect(destination.hasAttribute('aria-busy')).toBe(false)
        expect(host.querySelector('.library-switch-loading')).toBeNull()
        await flush(() => grid.resolve({ series: [], unfiled: [] }))
        await land()
        expect(column.querySelector('nav a[aria-current="page"]')).toBe(current)
        expect(host.querySelector('main p')?.textContent).toBe('Source page')
      },
    )

    it('closes when the window leaves the phone layout, where the column is the sidebar again', async () => {
      const media = fakeMatchMedia()
      vi.stubGlobal('matchMedia', media.matchMedia)
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      openMenu(host)
      expect(media.matchMedia).toHaveBeenCalledWith(SIDEBAR_LAYOUT)
      act(() => {
        media.widen()
      })
      expect(menuButton(host).getAttribute('aria-expanded')).toBe('false')
    })

    it('draws the wordmark at the top of the column as a link to /, and as the bar’s way home, each named for both', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      const top = menu(host).firstElementChild
      expect([
        top?.tagName,
        top?.getAttribute('href'),
        top?.getAttribute('aria-label'),
        top?.firstElementChild?.classList.contains('wordmark'),
      ]).toEqual(['A', '/', 'taiyaku, Libraries', true])
      const home = host.querySelector('.phone-bar a[href="/"]')
      expect([
        home?.firstElementChild?.classList.contains('wordmark'),
        home?.getAttribute('aria-label'),
      ]).toEqual([true, 'taiyaku, Libraries'])
      // Search is the Library view's bar (spec §2), so its icon goes there.
      expect(
        host
          .querySelector('.phone-bar a[aria-label="Search"]')
          ?.getAttribute('href'),
      ).toBe('/')
    })
  })

  describe('the skip link — O174', () => {
    it('is the shell’s first element, and points at main', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      const link = host.querySelector('.library')?.firstElementChild
      expect(link?.tagName).toBe('A')
      expect(link?.textContent).toBe('Skip to content')
      expect(link?.getAttribute('href')).toBe('#content')
      const main = host.querySelector('main')
      expect(main?.id).toBe('content')
      // Not focusable until the link is used: a standing `tabindex` would
      // take focus on every click inside it.
      expect(main?.hasAttribute('tabindex')).toBe(false)
    })

    it('moves focus to main and leaves the URL alone', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      const link = host.querySelector('.skip-link')
      if (!link) throw new Error('no skip link')
      const before = window.location.href
      const click = new MouseEvent('click', { bubbles: true, cancelable: true })
      act(() => {
        link.dispatchEvent(click)
      })
      expect(click.defaultPrevented).toBe(true)
      expect(document.activeElement).toBe(host.querySelector('main'))
      const main = host.querySelector('main')
      expect(main?.getAttribute('tabindex')).toBe('-1')
      // …and only for as long as it holds that focus.
      act(() => {
        main?.blur()
      })
      expect(main?.hasAttribute('tabindex')).toBe(false)
      expect(window.location.href).toBe(before)
    })

    it('is inert while the drawer is open, as the bar and main are', async () => {
      const host = await settle(
        <Shell>
          <p>x</p>
        </Shell>,
      )
      const link = host.querySelector('.skip-link')
      expect(link?.hasAttribute('inert')).toBe(false)
      openMenu(host)
      expect(link?.hasAttribute('inert')).toBe(true)
    })
  })

  describe('search hotkey', () => {
    function rect(top: number, bottom: number): DOMRect {
      return {
        top,
        bottom,
        left: 0,
        right: 400,
        width: 400,
        height: bottom - top,
        x: 0,
        y: top,
        toJSON: () => ({}),
      }
    }

    async function settleAt(
      ui: React.ReactNode,
      initialEntries: string[],
      me?: Me,
    ): Promise<HTMLElement> {
      let host: HTMLElement | undefined
      await act(async () => {
        host = mount(
          <MemoryRouter initialEntries={initialEntries}>
            <GateContext.Provider
              value={me ? { who: me, signOut: () => {} } : undefined}
            >
              {ui}
            </GateContext.Provider>
          </MemoryRouter>,
        )
        await Promise.resolve()
        await Promise.resolve()
      })
      if (!host) throw new Error('nothing mounted')
      return host
    }

    function pressSlash(target: EventTarget = document.body): KeyboardEvent {
      const event = new KeyboardEvent('keydown', {
        key: '/',
        bubbles: true,
        cancelable: true,
      })
      act(() => {
        target.dispatchEvent(event)
      })
      return event
    }

    function floatingLabel(host: HTMLElement): HTMLLabelElement | null {
      return host.querySelector<HTMLLabelElement>(
        'label.search-box[data-floating]',
      )
    }

    function setInputValue(input: HTMLInputElement, value: string): void {
      const setter = Object.getOwnPropertyDescriptor(
        HTMLInputElement.prototype,
        'value',
      )?.set
      if (!setter) throw new Error('missing input value setter')
      setter.call(input, value)
      input.dispatchEvent(new Event('input', { bubbles: true }))
    }

    function navigateProbe(onReady: (navigate: (to: string) => void) => void) {
      function Probe() {
        const navigate = useNavigate()
        onReady((to) => navigate(to))
        return null
      }
      return <Probe />
    }

    function locationProbe() {
      function Probe() {
        const { pathname, search } = useLocation()
        return <output data-testid="loc">{pathname + search}</output>
      }
      return <Probe />
    }

    it('focuses #library-search inline with preventScroll when it is visible in view', async () => {
      vi.stubGlobal('innerHeight', 800)
      const host = await settleAt(
        <Shell>
          <Library />
        </Shell>,
        ['/'],
      )
      const main = host.querySelector<HTMLElement>('main')
      const box = host.querySelector<HTMLInputElement>('#library-search')
      if (!main || !box) throw new Error('expected main and #library-search')
      main.getBoundingClientRect = () => rect(0, 800)
      box.getBoundingClientRect = () => rect(24, 64)
      const focusSpy = vi.spyOn(box, 'focus')

      const event = pressSlash()

      expect(event.defaultPrevented).toBe(true)
      expect(focusSpy).toHaveBeenCalledWith({ preventScroll: true })
      expect(document.activeElement).toBe(box)
      expect(floatingLabel(host)).toBeNull()
      expect(main.hasAttribute('inert')).toBe(false)
    })

    it('floats the same #library-search box when scrolled above main, and unfloats on Escape or scroll back to top', async () => {
      vi.stubGlobal('innerHeight', 800)
      const host = await settleAt(
        <Shell>
          <Library />
        </Shell>,
        ['/'],
      )
      const main = host.querySelector<HTMLElement>('main')
      const head = host.querySelector<HTMLElement>('.page-head')
      const box = host.querySelector<HTMLInputElement>('#library-search')
      if (!main || !head || !box)
        throw new Error('expected main, .page-head, and #library-search')
      main.getBoundingClientRect = () => rect(0, 800)
      head.getBoundingClientRect = () => rect(-60, -20)
      box.getBoundingClientRect = () => rect(-60, -20)
      const focusSpy = vi.spyOn(box, 'focus')

      const event = pressSlash()

      expect(event.defaultPrevented).toBe(true)
      expect(floatingLabel(host)?.contains(box)).toBe(true)
      expect(focusSpy).toHaveBeenCalledWith({ preventScroll: true })
      expect(document.activeElement).toBe(box)
      expect(main.hasAttribute('inert')).toBe(false)

      // Scrolling .page-head back into view unfloats while keeping focus.
      head.getBoundingClientRect = () => rect(16, 56)
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)).toBeNull()
      expect(document.activeElement).toBe(box)

      // Pressing Escape blurs the search bar without clearing text.
      act(() => {
        box.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
      expect(document.activeElement).not.toBe(box)
    })

    it('unfloats #library-search on Escape while scrolled down', async () => {
      vi.stubGlobal('innerHeight', 800)
      const host = await settleAt(
        <Shell>
          <Library />
        </Shell>,
        ['/'],
      )
      const main = host.querySelector<HTMLElement>('main')
      const box = host.querySelector<HTMLInputElement>('#library-search')
      if (!main || !box) throw new Error('expected main and #library-search')
      main.getBoundingClientRect = () => rect(0, 800)
      box.getBoundingClientRect = () => rect(-60, -20)

      pressSlash()
      expect(floatingLabel(host)?.contains(box)).toBe(true)

      act(() => {
        box.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
      expect(document.activeElement).not.toBe(box)
      expect(floatingLabel(host)).toBeNull()
    })

    it('opens a floating search bar on /series/1?library=2 and submits to /?library=2&q=…', async () => {
      vi.mocked(library.status).mockResolvedValue({
        libraries: [
          { id: 1, name: 'Manga', scanned: true },
          { id: 2, name: 'Comics', scanned: true },
        ],
        arrangement: topLevel(1, 2),
        restricted: false,
      })
      const host = await settleAt(
        <Shell>
          <Routes>
            <Route path="/" element={locationProbe()} />
            <Route path="/series/:id" element={<Series />} />
          </Routes>
        </Shell>,
        ['/series/1?library=2'],
      )

      const event = pressSlash()
      const input = floatingLabel(host)?.querySelector<HTMLInputElement>(
        'input[type="search"]',
      )
      expect(event.defaultPrevented).toBe(true)
      expect(input?.placeholder).toBe('Search Comics')
      expect(document.activeElement).toBe(input)
      if (!input) throw new Error('expected floating search input')

      act(() => {
        setInputValue(input, 'yotsuba')
        input.form?.dispatchEvent(
          new Event('submit', { bubbles: true, cancelable: true }),
        )
      })

      expect(floatingLabel(host)).toBeNull()
      expect(host.querySelector('[data-testid="loc"]')?.textContent).toBe(
        '/?library=2&q=yotsuba',
      )
    })

    /** Two groups of one library each, `Shelves` (7) and `Long boxes` (8). */
    const inGroups = (): void => {
      vi.mocked(library.status).mockResolvedValue({
        libraries: [
          { id: 1, name: 'Manga', scanned: true },
          { id: 2, name: 'Comics', scanned: true },
        ],
        arrangement: [
          { kind: 'group', id: 7, name: 'Shelves', libraries: [1] },
          { kind: 'group', id: 8, name: 'Long boxes', libraries: [2] },
        ],
        restricted: false,
      })
    }

    it('opens a floating search bar on /series/1?group=7 and submits to /?group=7&q=…', async () => {
      inGroups()
      const host = await settleAt(
        <Shell>
          <Routes>
            <Route path="/" element={locationProbe()} />
            <Route path="/series/:id" element={<Series />} />
          </Routes>
        </Shell>,
        ['/series/1?group=7'],
      )

      pressSlash()
      const input = floatingLabel(host)?.querySelector<HTMLInputElement>(
        'input[type="search"]',
      )
      if (!input) throw new Error('expected floating search input')
      expect(input.placeholder).toBe('Search Shelves')
      expect(document.activeElement).toBe(input)

      act(() => {
        setInputValue(input, 'yotsuba')
        input.form?.dispatchEvent(
          new Event('submit', { bubbles: true, cancelable: true }),
        )
      })

      expect(floatingLabel(host)).toBeNull()
      expect(host.querySelector('[data-testid="loc"]')?.textContent).toBe(
        '/?group=7&q=yotsuba',
      )
    })

    it('closes the floating search bar as one group gives way to another', async () => {
      inGroups()
      let navigate: ((to: string) => void) | undefined
      const host = await settleAt(
        <Shell>
          <p>x</p>
          {navigateProbe((fn) => {
            navigate = fn
          })}
        </Shell>,
        ['/series/1?group=7'],
      )
      pressSlash()
      expect(floatingLabel(host)).not.toBeNull()

      await act(async () => {
        navigate?.('/series/1?group=8')
        await Promise.resolve()
      })

      expect(floatingLabel(host)).toBeNull()
    })

    it('ignores / on a group the status does not list', async () => {
      inGroups()
      const host = await settleAt(
        <Shell>
          <p>x</p>
        </Shell>,
        ['/?group=9'],
      )

      const event = pressSlash()

      expect(event.defaultPrevented).toBe(false)
      expect(floatingLabel(host)).toBeNull()
    })

    it('closes detached floating search bar on Escape, empty submit, or outside blur, ignoring IME Escape', async () => {
      const host = await settleAt(
        <Shell>
          <button type="button" data-testid="opener">
            Open
          </button>
        </Shell>,
        ['/about'],
      )
      const opener = host.querySelector<HTMLButtonElement>(
        '[data-testid="opener"]',
      )
      if (!opener) throw new Error('expected opener button')

      pressSlash(opener)
      let input = floatingLabel(host)?.querySelector<HTMLInputElement>(
        'input[type="search"]',
      )
      expect(input).toBeInstanceOf(HTMLInputElement)
      expect(document.activeElement).toBe(input)

      // Safari IME Escape (keyCode 229) is ignored.
      const imeEsc = new KeyboardEvent('keydown', {
        key: 'Escape',
        bubbles: true,
        cancelable: true,
      })
      Object.defineProperty(imeEsc, 'keyCode', { value: 229 })
      act(() => {
        input?.dispatchEvent(imeEsc)
      })
      expect(floatingLabel(host)).not.toBeNull()

      // Plain Escape blurs and closes.
      act(() => {
        input?.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
      expect(floatingLabel(host)).toBeNull()
      expect(document.activeElement).not.toBe(input)

      // Empty submit closes without navigating.
      pressSlash(opener)
      input = floatingLabel(host)?.querySelector<HTMLInputElement>(
        'input[type="search"]',
      )
      act(() => {
        input?.form?.dispatchEvent(
          new Event('submit', { bubbles: true, cancelable: true }),
        )
      })
      expect(floatingLabel(host)).toBeNull()

      // Outside blur closes.
      pressSlash(opener)
      expect(floatingLabel(host)).not.toBeNull()
      act(() => {
        opener.focus()
      })
      expect(floatingLabel(host)).toBeNull()
    })

    it('ignores / when status.libraries is empty', async () => {
      vi.mocked(library.status).mockResolvedValue({
        libraries: [],
        arrangement: [],
        restricted: false,
      })
      const host = await settleAt(
        <Shell>
          <p>x</p>
        </Shell>,
        ['/'],
      )

      const event = pressSlash()

      expect(event.defaultPrevented).toBe(false)
      expect(floatingLabel(host)).toBeNull()
    })

    it('ignores / when ?library=invalid', async () => {
      const host = await settleAt(
        <Shell>
          <p>x</p>
        </Shell>,
        ['/?library=invalid'],
      )

      const event = pressSlash()

      expect(event.defaultPrevented).toBe(false)
      expect(floatingLabel(host)).toBeNull()
    })

    it.each(['input', 'textarea'] as const)(
      'ignores / when focus is in a %s',
      async (tag) => {
        const host = await settleAt(
          <Shell>
            {tag === 'input' ? (
              <input type="text" data-testid="field" />
            ) : (
              <textarea data-testid="field" />
            )}
          </Shell>,
          ['/'],
        )
        const field = host.querySelector<HTMLElement>('[data-testid="field"]')
        if (!field) throw new Error('expected field')
        field.focus()

        const event = pressSlash(field)

        expect(event.defaultPrevented).toBe(false)
        expect(floatingLabel(host)).toBeNull()
      },
    )

    it('ignores / when the phone menu drawer is open', async () => {
      const host = await settleAt(
        <Shell>
          <p>x</p>
        </Shell>,
        ['/'],
      )
      openMenu(host)

      const event = pressSlash()

      expect(event.defaultPrevented).toBe(false)
      expect(floatingLabel(host)).toBeNull()
    })

    it('ignores / when another aria-modal dialog is open', async () => {
      const host = await settleAt(
        <Shell>
          <div role="dialog" aria-modal="true" aria-label="Other">
            Other
          </div>
        </Shell>,
        ['/'],
      )

      const event = pressSlash()

      expect(event.defaultPrevented).toBe(false)
      expect(floatingLabel(host)).toBeNull()
    })

    it('closes floating search bar on navigation', async () => {
      let navigate: ((to: string) => void) | undefined
      const host = await settleAt(
        <Shell>
          <p>x</p>
          {navigateProbe((fn) => {
            navigate = fn
          })}
        </Shell>,
        ['/about'],
      )
      if (!navigate) throw new Error('expected navigate')

      pressSlash()
      expect(floatingLabel(host)).not.toBeNull()

      await act(async () => {
        navigate?.('/series/7')
        await Promise.resolve()
      })

      expect(floatingLabel(host)).toBeNull()
    })

    it('resets floating search bar on reveal without stealing focus', async () => {
      const tree = (reveals: number) => (
        <MemoryRouter initialEntries={['/about']}>
          <Reveals.Provider value={reveals}>
            <Shell>
              <button type="button" data-testid="opener">
                Open
              </button>
            </Shell>
          </Reveals.Provider>
        </MemoryRouter>
      )
      let host: HTMLElement | undefined
      await act(async () => {
        host = mount(tree(0))
        await Promise.resolve()
        await Promise.resolve()
      })
      if (!host) throw new Error('nothing mounted')

      pressSlash()
      expect(floatingLabel(host)).not.toBeNull()

      rerender(tree(1))

      expect(floatingLabel(host)).toBeNull()
    })

    it('closes floating search bar when LIBRARY_STATUS removes all libraries', async () => {
      vi.mocked(library.status)
        .mockResolvedValueOnce({
          libraries: [{ id: 1, name: 'Manga', scanned: true }],
          arrangement: topLevel(1),
          restricted: false,
        })
        .mockResolvedValueOnce({
          libraries: [],
          arrangement: [],
          restricted: false,
        })
      const host = await settleAt(
        <Shell>
          <p>x</p>
          {rereadProbe()}
        </Shell>,
        ['/about'],
      )

      pressSlash()
      expect(floatingLabel(host)).not.toBeNull()

      await reread(host)

      expect(floatingLabel(host)).toBeNull()
    })

    it('stays hidden on scroll when not searching', async () => {
      vi.stubGlobal('innerHeight', 800)
      const host = await settleAt(
        <Shell>
          <Library />
        </Shell>,
        ['/'],
      )
      const main = host.querySelector<HTMLElement>('main')
      const head = host.querySelector<HTMLElement>('.page-head')
      if (!main || !head) throw new Error('expected main and head')
      main.getBoundingClientRect = () => rect(0, 800)
      head.getBoundingClientRect = () => rect(-80, -40)
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)).toBeNull()
    })

    it('follows scroll when #library-search is focused even with an empty query', async () => {
      vi.stubGlobal('innerHeight', 800)
      const host = await settleAt(
        <Shell>
          <Library />
        </Shell>,
        ['/'],
      )
      const main = host.querySelector<HTMLElement>('main')
      const head = host.querySelector<HTMLElement>('.page-head')
      const box = host.querySelector<HTMLInputElement>('#library-search')
      if (!main || !head || !box) throw new Error('expected main, head, box')
      main.getBoundingClientRect = () => rect(0, 800)
      head.getBoundingClientRect = () => rect(16, 56)
      box.focus()

      head.getBoundingClientRect = () => rect(-80, -40)
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)?.contains(box)).toBe(true)
      expect(document.activeElement).toBe(box)

      // Blurring an empty floating bar drops it.
      act(() => {
        box.blur()
      })
      expect(floatingLabel(host)).toBeNull()
    })

    it('auto-floats on scroll when searching without stealing focus, and hides on Escape until / or scrolling back to top', async () => {
      vi.stubGlobal('innerHeight', 800)
      const host = await settleAt(
        <Shell>
          <Library />
        </Shell>,
        ['/?q=oshi'],
      )
      const main = host.querySelector<HTMLElement>('main')
      const head = host.querySelector<HTMLElement>('.page-head')
      const box = host.querySelector<HTMLInputElement>('#library-search')
      if (!main || !head || !box) throw new Error('expected main, head, box')
      main.getBoundingClientRect = () => rect(0, 800)
      head.getBoundingClientRect = () => rect(-80, -40)
      box.getBoundingClientRect = () => rect(-80, -40)

      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)?.contains(box)).toBe(true)
      expect(document.activeElement).not.toBe(box)

      // Pressing Escape while unfocused dismisses the floating bar and keeps it
      // hidden across further downward scroll.
      act(() => {
        document.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
      expect(floatingLabel(host)).toBeNull()

      head.getBoundingClientRect = () => rect(-200, -160)
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)).toBeNull()

      // Pressing / brings it back focused.
      pressSlash()
      expect(floatingLabel(host)?.contains(box)).toBe(true)
      expect(document.activeElement).toBe(box)

      // Escape inside the focused box blurs and hides again.
      act(() => {
        box.dispatchEvent(
          new KeyboardEvent('keydown', {
            key: 'Escape',
            bubbles: true,
            cancelable: true,
          }),
        )
      })
      expect(floatingLabel(host)).toBeNull()
      expect(document.activeElement).not.toBe(box)

      // Scrolling back to the top resets dismissal so scrolling down again floats it.
      head.getBoundingClientRect = () => rect(16, 56)
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      head.getBoundingClientRect = () => rect(-100, -60)
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)?.contains(box)).toBe(true)
      expect(document.activeElement).not.toBe(box)
    })

    it('pins #library-search at the desktop dock, resizes with .select-tools, transitions to floating on scroll, and unpins on phone layout', async () => {
      vi.stubGlobal('innerHeight', 800)
      let sidebarMatches = true
      vi.stubGlobal('matchMedia', (query: string) => ({
        matches: query === SIDEBAR_LAYOUT ? sidebarMatches : !sidebarMatches,
        media: query,
        addEventListener: () => {},
        removeEventListener: () => {},
      }))
      let onResize: ResizeObserverCallback | undefined
      class FakeResizeObserver {
        constructor(callback: ResizeObserverCallback) {
          onResize = callback
        }
        observe() {}
        unobserve() {}
        disconnect() {}
      }
      vi.stubGlobal('ResizeObserver', FakeResizeObserver)

      const host = await settleAt(
        <Shell>
          <Library />
        </Shell>,
        ['/'],
      )
      const main = host.querySelector<HTMLElement>('main')
      const head = host.querySelector<HTMLElement>('.page-head')
      const tools = host.querySelector<HTMLElement>('.select-tools')
      const entry = host.querySelector<HTMLElement>('.select-entry')
      const box = host.querySelector<HTMLInputElement>('#library-search')
      if (!main || !head || !tools || !entry || !box) {
        throw new Error('expected main, head, select-tools, entry, and box')
      }
      const boxRect = (top: number, left: number, width: number) =>
        ({
          top,
          bottom: top + 38,
          left,
          right: left + width,
          width,
          height: 38,
          x: left,
          y: top,
          toJSON: () => ({}),
        }) as DOMRect
      main.getBoundingClientRect = () => rect(0, 800)
      head.getBoundingClientRect = () => boxRect(16, 248, 800)
      tools.getBoundingClientRect = () => boxRect(16, 248, 800)
      entry.getBoundingClientRect = () => boxRect(16, 700, 70)
      box.getBoundingClientRect = () => boxRect(16, 248, 440)

      act(() => {
        box.focus()
      })
      const pinnedLabel = host.querySelector<HTMLLabelElement>(
        'label.search-box[data-pinned]',
      )
      expect(pinnedLabel?.contains(box)).toBe(true)
      expect(floatingLabel(host)).toBeNull()
      expect(
        pinnedLabel?.style.getPropertyValue('--floating-search-left'),
      ).toBe('248px')
      expect(
        pinnedLabel?.style.getPropertyValue('--floating-search-width'),
      ).toBe('440px')

      // Narrowing the desktop container recalculates slot width via ResizeObserver.
      entry.getBoundingClientRect = () => boxRect(16, 620, 70)
      act(() => {
        onResize?.([], {} as ResizeObserver)
      })
      expect(
        pinnedLabel?.style.getPropertyValue('--floating-search-width'),
      ).toBe('372px')

      // Scrolling down promotes pinned -> floating without re-measuring.
      head.getBoundingClientRect = () => boxRect(-100, 248, 800)
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)?.contains(box)).toBe(true)
      expect(host.querySelector('label.search-box[data-pinned]')).toBeNull()

      // Scrolling further while already floating keeps it floating and syncs top.
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)?.contains(box)).toBe(true)

      // Scrolling back to top returns floating -> pinned while still focused.
      head.getBoundingClientRect = () => boxRect(16, 248, 800)
      act(() => {
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)).toBeNull()
      expect(host.querySelector('label.search-box[data-pinned]')).not.toBeNull()

      // A ResizeObserver tick while main.scrollTop > 0 leaves pin handling to scroll.
      main.scrollTop = 24
      act(() => {
        onResize?.([], {} as ResizeObserver)
      })
      expect(host.querySelector('label.search-box[data-pinned]')).not.toBeNull()
      main.scrollTop = 0

      // If .page-head shifts below the dock line, ResizeObserver releases data-pinned.
      head.getBoundingClientRect = () => boxRect(56, 248, 800)
      act(() => {
        onResize?.([], {} as ResizeObserver)
      })
      expect(host.querySelector('label.search-box[data-pinned]')).toBeNull()

      // Returning .page-head to dock and refocusing re-pins; crossing to phone unpins.
      head.getBoundingClientRect = () => boxRect(16, 248, 800)
      act(() => {
        box.blur()
      })
      act(() => {
        box.focus()
      })
      expect(host.querySelector('label.search-box[data-pinned]')).not.toBeNull()

      // Leaving the box with no query releases the pin without waiting for a scroll.
      act(() => {
        box.blur()
      })
      expect(host.querySelector('label.search-box[data-pinned]')).toBeNull()
      act(() => {
        box.focus()
      })
      expect(host.querySelector('label.search-box[data-pinned]')).not.toBeNull()

      sidebarMatches = false
      act(() => {
        onResize?.([], {} as ResizeObserver)
      })
      expect(host.querySelector('label.search-box[data-pinned]')).toBeNull()
    })

    it('floats the pinned box again in the commit that restores the grid scroll, before any scroll event', async () => {
      vi.stubGlobal('innerHeight', 800)
      vi.stubGlobal('matchMedia', (query: string) => ({
        matches: query === SIDEBAR_LAYOUT,
        media: query,
        addEventListener: () => {},
        removeEventListener: () => {},
      }))
      const host = await settleAt(
        <Shell>
          <Library />
        </Shell>,
        ['/'],
      )
      const main = host.querySelector<HTMLElement>('main')
      const head = host.querySelector<HTMLElement>('.page-head')
      const box = host.querySelector<HTMLInputElement>('#library-search')
      if (!main || !head || !box) {
        throw new Error('expected main, head, and box')
      }
      main.style.overflowY = 'auto'
      Object.defineProperty(main, 'scrollHeight', { value: 2000 })
      Object.defineProperty(main, 'clientHeight', { value: 800 })
      main.getBoundingClientRect = () => rect(0, 800)
      head.getBoundingClientRect = () =>
        rect(16 - main.scrollTop, 54 - main.scrollTop)
      box.getBoundingClientRect = () => rect(16, 54)
      const pinned = () => host.querySelector('label.search-box[data-pinned]')

      main.scrollTop = 600
      act(() => {
        box.focus()
        main.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)?.contains(box)).toBe(true)

      await act(async () => {
        setInputValue(box, 'a')
      })
      expect(main.scrollTop).toBe(0)
      expect(pinned()?.contains(box)).toBe(true)

      await act(async () => {
        setInputValue(box, '')
      })
      expect(main.scrollTop).toBe(600)
      expect(floatingLabel(host)?.contains(box)).toBe(true)
      expect(pinned()).toBeNull()
    })

    it('floats via FloatingSearchContext.startFloating', async () => {
      let api: ReturnType<typeof useFloatingSearch>
      function Probe() {
        api = useFloatingSearch()
        return null
      }
      const host = await settleAt(
        <Shell>
          <Library />
          <Probe />
        </Shell>,
        ['/'],
      )
      const box = host.querySelector<HTMLInputElement>('#library-search')
      if (!box) throw new Error('expected #library-search')
      box.getBoundingClientRect = () => rect(16, 56)

      act(() => {
        api?.startFloating()
      })
      expect(floatingLabel(host)?.contains(box)).toBe(true)
      expect(document.activeElement).toBe(box)

      act(() => {
        api?.stopFloating()
      })
      expect(floatingLabel(host)).toBeNull()
    })

    it('tracks detached scroll, closes detached bar when opening menu drawer, and resets dismissal on ?q= change', async () => {
      let go: (to: string) => void = () => {}
      const host = await settleAt(
        <Shell>
          {navigateProbe((n) => {
            go = n
          })}
          <Series />
        </Shell>,
        ['/series/1'],
      )
      pressSlash()
      expect(floatingLabel(host)).not.toBeNull()
      act(() => {
        window.dispatchEvent(new Event('scroll'))
      })
      expect(floatingLabel(host)).not.toBeNull()

      const menuBtn = host.querySelector<HTMLButtonElement>('.menu-button')
      act(() => {
        menuBtn?.click()
      })
      expect(floatingLabel(host)).toBeNull()

      await act(async () => {
        go('/?q=a')
        await Promise.resolve()
      })
      await act(async () => {
        go('/?q=b')
        await Promise.resolve()
      })
    })
  })
})
