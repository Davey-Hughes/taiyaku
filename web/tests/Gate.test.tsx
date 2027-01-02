/**
 * The sign-in gate, against a real `fetch`.
 *
 * **Nothing here mocks `api.ts`**, and that is the point. `Library.test.tsx`
 * mocks `../src/library` wholesale, so no test in it ever reaches `api.ts`'s
 * `request` and none of them can see a 401 at all. These tests stub `fetch`
 * and let the real `getJson`, `Unauthenticated` and `whenSignedOut` run, so
 * what they pin is the path a browser actually takes.
 */
import { act, StrictMode, useLayoutEffect } from 'react'
import { BrowserRouter, MemoryRouter, useLocation } from 'react-router'
import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { getJson, type Me } from '../src/api'
import { forgetBack } from '../src/back'
import { openBook } from '../src/book'
import { leaveBookPreload, preloadBook } from '../src/bookPreload'
import { Gate } from '../src/Gate.tsx'
import { useGate } from '../src/gate'
import { PositionSaveSession } from '../src/positionSaves'
import { saveDirection, unsavedDirection } from '../src/readingDirection'
import { entryOf, read, readSet } from '../src/reads'
import { type ScanFeed, useScanFeed } from '../src/scanFeed'
import { lastLibraryAddress, useKeptScroll } from '../src/scrollKeeper'
import { deferred } from './support/async'
import { mount, rerender } from './support/mount'
import { feedJob, serveFeed } from './support/scanFeed'

// Wrapped, not replaced: the gate's call is what these tests count, and the
// record it empties is `back.ts`'s own.
vi.mock('../src/back', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../src/back')>()
  return { ...actual, forgetBack: vi.fn(actual.forgetBack) }
})

const ADMIN: Me = {
  user_id: 7,
  admin: true,
  can_download: true,
  can_stream: true,
  can_stamp: false,
}

/**
 * A server that holds one session, so signing in changes what `/api/me`
 * answers — the whole of what "signing in reveals the library" means.
 */
function server(who: Me | null = null) {
  let session = who
  const calls: string[] = []
  const handler = vi.fn(async (input: string, init?: RequestInit) => {
    const url = String(input)
    calls.push(url)
    if (url === '/api/session' && init?.method === 'POST') {
      session = ADMIN
      return new Response(null, { status: 204 })
    }
    if (session === null) return new Response('', { status: 401 })
    return new Response(JSON.stringify(session), {
      status: 200,
      headers: { 'content-type': 'application/json' },
    })
  })
  vi.stubGlobal('fetch', handler)
  return {
    calls,
    /** End the session server-side, the way another browser revoking it does. */
    revoke: () => {
      session = null
    },
  }
}

/** Let the gate's `me()` and everything it starts finish. */
async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0))
  })
}

/**
 * What the gate guards: reads the context, and can make a call that 401s.
 *
 * Declared inside a function rather than at module scope, which is where two of
 * this project's lint rules meet: `style/useComponentExportOnlyModules` (on by
 * name — `biome.jsonc` says why) refuses an unexported component at module
 * scope, and `suspicious/noExportsInTest` refuses the export that would satisfy
 * it. A component declared inside a function is outside both, which is the
 * shape `Routes.test.tsx`'s `Nav` already uses.
 */
function probe() {
  function Guarded() {
    const gate = useGate()
    return (
      <div>
        <p data-testid="who">
          {gate === undefined
            ? 'no gate'
            : `${gate.who.user_id}/${gate.who.admin}`}
        </p>
        <button
          type="button"
          data-testid="sign-out"
          onClick={() => gate?.signOut()}
        >
          sign out
        </button>
        <button
          type="button"
          data-testid="call"
          onClick={() => {
            // The rejection is swallowed here exactly as every write in `App`
            // swallows its own — which is the case `whenSignedOut` exists for.
            void getJson('/api/library/status').catch(() => undefined)
          }}
        >
          call
        </button>
      </div>
    )
  }
  return <Guarded />
}

const show = async () => {
  const host = mount(<Gate>{probe()}</Gate>)
  await settle()
  return host
}

/**
 * A Library view's scroll keeper, drawn at `/?show=multi` in a router of its
 * own beside the gate, which makes that the last Library view's address.
 * Declared inside a function for the reason `probe` gives.
 */
function keepALibraryView() {
  function Kept() {
    useKeptScroll(true, { library: true })
    return null
  }
  mount(
    <MemoryRouter initialEntries={['/?show=multi']}>
      <Kept />
    </MemoryRouter>,
  )
}

/**
 * A page drawing the scan feed, its `ended` and its jobs' ids, or `none`
 * before an answer. Declared inside a function for the reason `probe` gives.
 */
function feedProbe() {
  function Feed() {
    const feed = useScanFeed()
    return (
      <p data-testid="feed">
        {feed === undefined
          ? 'none'
          : `${feed.ended}: ${(feed.jobs ?? []).map((job) => job.id).join(',')}`}
      </p>
    )
  }
  return <Feed />
}

/** An administrator's feed, which names a job and its directory's path. */
const ADMIN_FEED: ScanFeed = {
  ended: 3,
  libraries: [{ id: 7, step: 'resolving' }],
  jobs: [feedJob({ id: 7 })],
}

/** A reader's feed, with no job in it. */
const READER_FEED: ScanFeed = { ended: 4, libraries: [] }

const feedDrawn = (host: HTMLElement) =>
  host.querySelector('[data-testid="feed"]')?.textContent

/** Submit the sign-in form, which the stub server always accepts. */
const signIn = async (host: HTMLElement) => {
  await act(async () => {
    form(host)?.dispatchEvent(
      new Event('submit', { bubbles: true, cancelable: true }),
    )
    await Promise.resolve()
  })
  await settle()
}

const form = (host: HTMLElement) => host.querySelector('form')
const guarded = (host: HTMLElement) =>
  host.querySelector('[data-testid="who"]')?.textContent

/** Type into an input the way a browser does — `Login.test.tsx`'s note. */
const type = (input: HTMLInputElement, value: string) => {
  act(() => {
    const setter = Object.getOwnPropertyDescriptor(
      HTMLInputElement.prototype,
      'value',
    )?.set
    setter?.call(input, value)
    input.dispatchEvent(new Event('input', { bubbles: true }))
  })
}

const click = async (host: HTMLElement, testid: string) => {
  await act(async () => {
    host
      .querySelector<HTMLButtonElement>(`[data-testid="${testid}"]`)
      ?.dispatchEvent(new MouseEvent('click', { bubbles: true }))
    await Promise.resolve()
  })
  await settle()
}

describe('the sign-in gate', () => {
  beforeEach(() => {
    vi.unstubAllGlobals()
  })

  it('draws nothing at all until me() has answered', async () => {
    server(ADMIN)
    const host = mount(<Gate>{probe()}</Gate>)
    // Synchronous, before `settle()`. Rendering the children first and
    // replacing them once the answer arrives would flash a library at every
    // signed-out visitor; rendering the login screen first would flash one at
    // every signed-in one.
    expect(host.innerHTML).toBe('')
    await settle()
    expect(guarded(host)).toBe('7/true')
  })

  /**
   * Spec C1 §5: "a 401 routes to the login screen rather than throwing", and
   * §10's test list: "401 routes to login rather than rendering an empty grid".
   */
  it('shows a signed-out visitor the sign-in screen, not what it guards', async () => {
    server(null)
    const host = await show()
    expect(form(host), 'the sign-in form').not.toBeNull()
    // The negative half: what the gate guards must not be mounted at all — a
    // screen that renders and then reports "not signed in" in a banner is the
    // failure this test pins.
    expect(host.querySelector('[data-testid="who"]')).toBeNull()
  })

  it('reveals what it guards on a successful sign-in, without a reload', async () => {
    const { calls } = server(null)
    const host = await show()
    const inputs = [...host.querySelectorAll('input')]
    const [name, password] = inputs as HTMLInputElement[]
    if (!name || !password) throw new Error('the form is missing its fields')
    type(name, 'davey')
    type(password, 'a password')
    await act(async () => {
      form(host)?.dispatchEvent(
        new Event('submit', { bubbles: true, cancelable: true }),
      )
      await Promise.resolve()
    })
    await settle()

    expect(form(host), 'the form has gone').toBeNull()
    expect(guarded(host)).toBe('7/true')
    // Asked again rather than assumed: `POST /api/session` answers 204 with no
    // body, so the account and its capabilities can only come from a second
    // `me()`. Two of them — the mount's and the sign-in's.
    expect(calls.filter((c) => c === '/api/me')).toHaveLength(2)
  })

  /**
   * A session that dies mid-read, noticed through a call whose own caller
   * swallowed the rejection — `api.ts`'s `whenSignedOut`, which is a
   * module-level slot and so can only be registered in one place. That place is
   * the gate.
   */
  it('lands on the sign-in screen when a 401 arrives later, from any call', async () => {
    const { revoke } = server(ADMIN)
    const host = await show()
    expect(guarded(host)).toBe('7/true')

    revoke()
    await click(host, 'call')

    expect(form(host), 'the sign-in form').not.toBeNull()
    expect(host.querySelector('[data-testid="who"]')).toBeNull()
  })

  it('signs out from the context, and back in again on the same page load', async () => {
    server(ADMIN)
    const host = await show()
    await click(host, 'sign-out')
    expect(form(host), 'the sign-in form').not.toBeNull()

    // The session is still good server-side — signing out here is the account
    // panel's button, and `logout()` is its own call. So the form's submit puts
    // the same account straight back.
    await act(async () => {
      form(host)?.dispatchEvent(
        new Event('submit', { bubbles: true, cancelable: true }),
      )
      await Promise.resolve()
    })
    await settle()
    expect(guarded(host)).toBe('7/true')
  })

  it.each(['sign-out', 'accepted viewer'] as const)(
    '%s aborts a pending book opening before old bytes can be used',
    async (boundary) => {
      const { calls } = server(ADMIN)
      const fetch = globalThis.fetch
      const response = deferred<Response>()
      let signal: AbortSignal | null | undefined
      vi.stubGlobal('fetch', (input: RequestInfo | URL, init?: RequestInit) => {
        if (input !== '/api/works/w/book') return fetch(input, init)
        calls.push(input)
        signal = init?.signal
        return response.promise
      })
      const host = boundary === 'sign-out' ? await show() : undefined
      preloadBook('w')
      const opened = openBook('w', () => true).catch((why: unknown) => why)
      try {
        if (host) await click(host, 'sign-out')
        else expect(guarded(await show())).toBe('7/true')

        const abortedBeforeAnswer = signal?.aborted
        response.resolve(
          Response.json({ title: 'Old book' }, { headers: { etag: '"old"' } }),
        )
        expect(await opened).toMatchObject({ name: 'AbortError' })
        expect(abortedBeforeAnswer).toBe(true)
        expect(
          calls.filter((call) => call === '/api/works/w/book'),
        ).toHaveLength(1)
      } finally {
        leaveBookPreload()
      }
    },
  )

  /** Spec §3.9: what the store keeps was read for the account that read it. */
  it('empties the read store on signing out', async () => {
    server(ADMIN)
    const host = await show()
    const kept = read('/api/kept', () => Promise.resolve('an answer'))
    await readSet([kept])
    expect(entryOf(kept)?.answer).toBe('an answer')

    await click(host, 'sign-out')
    expect(form(host), 'the sign-in form').not.toBeNull()
    expect(entryOf(kept)).toBeUndefined()
  })

  it('empties the read store on signing in', async () => {
    server(ADMIN)
    const host = await show()
    await click(host, 'sign-out')
    const kept = read('/api/kept', () => Promise.resolve('an answer'))
    await readSet([kept])
    expect(entryOf(kept)?.answer).toBe('an answer')

    await act(async () => {
      form(host)?.dispatchEvent(
        new Event('submit', { bubbles: true, cancelable: true }),
      )
      await Promise.resolve()
    })
    await settle()
    expect(guarded(host)).toBe('7/true')
    expect(entryOf(kept)).toBeUndefined()
  })

  /** The scroll keeper's address and scrolls were the account's too. */
  it('forgets the last Library view on signing out', async () => {
    server(ADMIN)
    const host = await show()
    keepALibraryView()
    expect(lastLibraryAddress()).toBe('/?show=multi')

    await click(host, 'sign-out')
    expect(form(host), 'the sign-in form').not.toBeNull()
    expect(lastLibraryAddress()).toBeUndefined()
  })

  /** The Back record names addresses the account drew, as the scroll keeper's address does. */
  it('forgets the Back record on signing out', async () => {
    server(ADMIN)
    const host = await show()
    vi.mocked(forgetBack).mockClear()

    await click(host, 'sign-out')
    expect(form(host), 'the sign-in form').not.toBeNull()
    expect(forgetBack).toHaveBeenCalledOnce()
  })

  it('forgets the Back record on signing in', async () => {
    server(ADMIN)
    const host = await show()
    await click(host, 'sign-out')
    vi.mocked(forgetBack).mockClear()

    await act(async () => {
      form(host)?.dispatchEvent(
        new Event('submit', { bubbles: true, cancelable: true }),
      )
      await Promise.resolve()
    })
    await settle()
    expect(guarded(host)).toBe('7/true')
    expect(forgetBack).toHaveBeenCalledOnce()
  })

  it('forgets the last Library view on signing in', async () => {
    server(ADMIN)
    const host = await show()
    await click(host, 'sign-out')
    keepALibraryView()
    expect(lastLibraryAddress()).toBe('/?show=multi')

    await act(async () => {
      form(host)?.dispatchEvent(
        new Event('submit', { bubbles: true, cancelable: true }),
      )
      await Promise.resolve()
    })
    await settle()
    expect(guarded(host)).toBe('7/true')
    expect(lastLibraryAddress()).toBeUndefined()
  })

  // The feed's last answer may be an administrator's, with paths and counts
  // a reader is never sent; held polls show what is drawn before the next
  // account's own first answer.
  it('forgets the scan feed’s last answer on signing out', async () => {
    server(ADMIN)
    const feed = serveFeed(ADMIN_FEED)
    const host = mount(
      <Gate>
        {probe()}
        {feedProbe()}
      </Gate>,
    )
    await settle()
    const drawn = [feedDrawn(host)]

    await click(host, 'sign-out')
    expect(form(host), 'the sign-in form').not.toBeNull()
    feed.answer(READER_FEED)
    const signedOut = feed.hold()
    // A page drawing the feed while no one is signed in, as nothing else can.
    drawn.push(feedDrawn(mount(feedProbe())))
    rerender(null)
    signedOut()

    const signedIn = feed.hold()
    await signIn(host)
    drawn.push(feedDrawn(host))
    signedIn()
    await settle()
    drawn.push(feedDrawn(host))
    expect(drawn).toEqual(['3: 7', 'none', 'none', '4: '])
  })

  it('forgets the scan feed’s last answer on signing in', async () => {
    server(ADMIN)
    const feed = serveFeed(READER_FEED)
    const host = mount(
      <Gate>
        {probe()}
        {feedProbe()}
      </Gate>,
    )
    await settle()
    await click(host, 'sign-out')
    feed.answer(ADMIN_FEED)
    const outside = mount(feedProbe())
    await settle()
    const kept = feedDrawn(outside)
    rerender(null)

    feed.answer(READER_FEED)
    const signedIn = feed.hold()
    await signIn(host)
    const atSignIn = feedDrawn(host)
    signedIn()
    await settle()
    expect([kept, atSignIn, feedDrawn(host)]).toEqual(['3: 7', 'none', '4: '])
  })

  it('logs a failure that is not a 401, and still offers the sign-in screen', async () => {
    const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
    vi.stubGlobal(
      'fetch',
      vi.fn().mockRejectedValue(new TypeError('Failed to fetch')),
    )
    const host = await show()
    // A server that is down and a server that wants a password look the same
    // from a login screen, so the difference goes where a developer can see it.
    expect(logged).toHaveBeenCalledWith(expect.any(TypeError))
    expect(form(host)).not.toBeNull()
    logged.mockRestore()
  })

  it('answers useGate with undefined where no gate is mounted above', async () => {
    server(ADMIN)
    // The case every screen's own test is in: mounted alone, with nothing
    // above. It has to be safe rather than a crash, and it has to read as "no
    // account known" rather than as an account.
    const host = mount(probe())
    await settle()
    expect(guarded(host)).toBe('no gate')
  })

  /** A choice is the account's that made it, whoever signs in next. */
  it.each(['sign-out', '401'] as const)(
    'drops a reading direction left waiting on a %s',
    async (how) => {
      const { revoke } = server(ADMIN)
      const answer = globalThis.fetch
      const held = deferred<Response>()
      const sent: string[] = []
      vi.stubGlobal('fetch', (input: string, init?: RequestInit) => {
        if (init?.method !== 'PUT') return answer(input, init)
        sent.push(String(init.body))
        return held.promise
      })
      const host = await show()
      void saveDirection({ kind: 'series', id: 42 }, 'ltr')
      const waited = saveDirection({ kind: 'library', id: 3 }, 'ltr')
      expect(sent).toHaveLength(1)

      if (how === '401') revoke()
      await click(host, how === '401' ? 'call' : 'sign-out')
      expect(form(host), 'the sign-in form').not.toBeNull()
      await signIn(host)
      expect(guarded(host)).toBe('7/true')
      held.resolve(new Response(null, { status: 204 }))
      await settle()

      expect(sent).toHaveLength(1)
      expect(await waited).toBe(false)
      expect(unsavedDirection({ kind: 'series', id: 42 })).toBeUndefined()
      expect(unsavedDirection({ kind: 'library', id: 3 })).toBeUndefined()
    },
  )

  it('invalidates an active position save session on signing out', async () => {
    server(ADMIN)
    const host = await show()
    const session = new PositionSaveSession()
    expect(session.active).toBe(true)

    await click(host, 'sign-out')
    expect(form(host), 'the sign-in form').not.toBeNull()
    expect(session.active).toBe(false)
  })

  it('invalidates an active position save session on a 401 sign-out', async () => {
    const { revoke } = server(ADMIN)
    const host = await show()
    const session = new PositionSaveSession()
    expect(session.active).toBe(true)

    revoke()
    await click(host, 'call')
    expect(form(host), 'the sign-in form').not.toBeNull()
    expect(session.active).toBe(false)
  })

  it('invalidates an active position save session on signing in', async () => {
    server(ADMIN)
    const host = await show()
    await click(host, 'sign-out')
    const session = new PositionSaveSession()
    expect(session.active).toBe(true)

    await signIn(host)
    expect(guarded(host)).toBe('7/true')
    expect(session.active).toBe(false)
  })
})

describe('the sign-in gate of a demo server', () => {
  beforeEach(() => {
    vi.unstubAllGlobals()
  })

  const VISITOR: Me = {
    user_id: 9,
    admin: false,
    can_download: false,
    can_stream: true,
    can_stamp: false,
    visitor: true,
  }

  /** The router's address, as the last page drawn had it. */
  let address = ''

  /**
   * `show`, under a router opened at `from`, as `main.tsx` puts the gate, and
   * with the `seeded` account where the server's own page named one.
   */
  const showAt = async (from = '/', seeded?: Me) => {
    function Address() {
      const { pathname, search } = useLocation()
      address = `${pathname}${search}`
      return null
    }
    const host = mount(
      <MemoryRouter initialEntries={[from]}>
        <Gate initialAccount={seeded}>{probe()}</Gate>
        <Address />
      </MemoryRouter>,
    )
    await settle()
    return host
  }

  /**
   * A server whose `GET /api/demo` is `answer`'s to give, and whose
   * `POST /api/demo` accepts, and signs the browser in as `visitor`. A name
   * and password sign it in as `ADMIN`.
   */
  function demoServer(
    answer: () => Promise<Response>,
    who: Me | null = null,
    visitor: Me | null = VISITOR,
  ) {
    let session = who
    const calls: string[] = []
    vi.stubGlobal('fetch', async (input: string, init?: RequestInit) => {
      calls.push(`${init?.method ?? 'GET'} ${input}`)
      if (input === '/api/demo') {
        // A copy, since a page can ask twice and one body is read once.
        if (init?.method !== 'POST') return (await answer()).clone()
        session = visitor
        return new Response(null, { status: 204 })
      }
      if (input === '/api/session') {
        session = ADMIN
        return new Response(null, { status: 204 })
      }
      return session === null
        ? new Response('', { status: 401 })
        : Response.json(session)
    })
    return {
      calls,
      revoke: () => {
        session = null
      },
    }
  }

  const start = (host: HTMLElement) =>
    [...host.querySelectorAll('button')].find(
      (one) => one.textContent === 'Start reading',
    )
  const asked = (calls: string[]) =>
    calls.filter((call) => call === 'GET /api/demo')
  const demo = () => Promise.resolve(Response.json({ open: true }))

  it.each([
    { open: true, form: false },
    { open: false, form: true },
  ])(
    'draws nothing until the server says whether it is a demo, then the one page: open $open',
    async ({ open, form: drawsForm }) => {
      const answer = deferred<Response>()
      const { calls } = demoServer(() => answer.promise)
      const host = await showAt()
      expect(calls).toEqual(['GET /api/me', 'GET /api/demo'])
      expect(host.innerHTML).toBe('')

      answer.resolve(Response.json({ open }))
      await settle()
      expect(form(host) !== null).toBe(drawsForm)
      expect(start(host) !== undefined).toBe(!drawsForm)
      expect(asked(calls)).toHaveLength(1)
    },
  )

  const POLICY = 'https://demo.example/privacy'
  const withPolicy = () =>
    Promise.resolve(Response.json({ open: true, privacy_url: POLICY }))
  const policy = (host: HTMLElement) =>
    host.querySelector('a')?.getAttribute('href')

  it.each([
    ['with the link to the policy it names', withPolicy, POLICY],
    ['with no link where it names none', demo, undefined],
  ])(
    'draws the demo’s page %s, at a first load and after a visit',
    async (_, answer, href) => {
      const { calls } = demoServer(answer)
      const host = await showAt()
      expect(start(host)).toBeDefined()
      expect(policy(host)).toBe(href)

      await act(async () => {
        start(host)?.click()
      })
      await settle()
      await click(host, 'sign-out')
      expect(start(host)).toBeDefined()
      expect(policy(host)).toBe(href)
      expect(asked(calls)).toHaveLength(1)
    },
  )

  it('offers another visit at once to a visitor named by its page, and the policy’s link once the server has named it', async () => {
    const answer = deferred<Response>()
    const { calls } = demoServer(() => answer.promise, VISITOR)
    const host = await showAt('/', VISITOR)
    await click(host, 'sign-out')
    expect(start(host)).toBeDefined()
    expect(policy(host)).toBeUndefined()

    answer.resolve(await withPolicy())
    await settle()
    expect(start(host)).toBeDefined()
    expect(policy(host)).toBe(POLICY)
    expect(asked(calls)).toHaveLength(1)
  })

  it('asks whether this is a demo beside the account, so that the form waits for no second round trip', async () => {
    const account = deferred<void>()
    const { calls } = demoServer(() =>
      Promise.resolve(Response.json({ open: false })),
    )
    const answering = globalThis.fetch
    vi.stubGlobal('fetch', async (input: string, init?: RequestInit) => {
      const answer = await answering(input, init)
      if (input === '/api/me') await account.promise
      return answer
    })
    const host = await showAt()
    expect(calls).toEqual(['GET /api/me', 'GET /api/demo'])
    expect(host.innerHTML).toBe('')

    account.resolve()
    await settle()
    expect(form(host)).not.toBeNull()
    expect(calls).toHaveLength(2)
  })

  it('opens what it guards before the demo question has an answer, and stays there after it', async () => {
    const answer = deferred<Response>()
    const { calls } = demoServer(() => answer.promise, ADMIN)
    const host = await showAt()
    expect(guarded(host)).toBe('7/true')
    expect(asked(calls)).toHaveLength(1)

    const drawn = host.innerHTML
    answer.resolve(Response.json({ open: true }))
    await settle()
    expect(host.innerHTML).toBe(drawn)
  })

  it('draws the form a second after the refusal where the demo question gets no answer, and leaves it there after a late one', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    onTestFinished(() => {
      vi.useRealTimers()
    })
    const pass = (ms: number) =>
      act(async () => {
        await vi.advanceTimersByTimeAsync(ms)
      })
    const answer = deferred<Response>()
    demoServer(() => answer.promise)
    const host = mount(
      <MemoryRouter>
        <Gate>{probe()}</Gate>
      </MemoryRouter>,
    )
    await pass(900)
    expect(host.innerHTML).toBe('')
    await pass(200)
    expect(form(host)).not.toBeNull()

    answer.resolve(Response.json({ open: true }))
    await pass(0)
    expect(form(host)).not.toBeNull()
    expect(start(host)).toBeUndefined()
  })

  it.each<[string, number, () => Promise<Response>]>([
    [
      'a 404',
      1,
      () => Promise.resolve(new Response('no such route', { status: 404 })),
    ],
    [
      'a refusal whose body says open',
      2,
      () => Promise.resolve(Response.json({ open: true }, { status: 500 })),
    ],
    [
      'a page of markup',
      2,
      () => Promise.resolve(new Response('<!doctype html>', { status: 200 })),
    ],
    [
      'a network error',
      2,
      () => Promise.reject(new TypeError('Failed to fetch')),
    ],
  ])(
    'draws the form where the demo question gets only %s, asked %i time(s)',
    async (_, times, answer) => {
      const { calls } = demoServer(answer)
      const host = await showAt()
      expect(form(host)).not.toBeNull()
      expect(start(host)).toBeUndefined()
      expect(asked(calls)).toHaveLength(times)
    },
  )

  it('opens what it guards on Start reading', async () => {
    demoServer(() => Promise.resolve(Response.json({ open: true })))
    const host = await showAt()
    await act(async () => {
      start(host)?.click()
    })
    await settle()
    expect(guarded(host)).toBe('9/false')
  })

  it('holds the whole page from Start reading until the visitor’s account is read', async () => {
    demoServer(() => Promise.resolve(Response.json({ open: true })))
    const host = await showAt()
    const answering = globalThis.fetch
    const account = deferred<void>()
    vi.stubGlobal('fetch', async (input: string, init?: RequestInit) => {
      if (input === '/api/me') await account.promise
      return answering(input, init)
    })
    await act(async () => {
      start(host)?.click()
    })
    await settle()
    expect(
      [...host.querySelectorAll('button')].map((one) =>
        one.getAttribute('aria-disabled'),
      ),
    ).toEqual(['true'])

    account.resolve()
    await settle()
    expect(guarded(host)).toBe('9/false')
  })

  // Each press makes an account, so a page that came back as it was would have
  // the person make one after another. What kind of server this is was settled
  // as the page loaded.
  it('keeps its page, says the browser kept no cookie, and asks nothing more, where the account is still refused after Start reading', async () => {
    const { calls } = demoServer(
      () => Promise.resolve(Response.json({ open: true })),
      null,
      null,
    )
    const host = await showAt()
    await act(async () => {
      start(host)?.click()
    })
    await settle()
    expect(calls).toEqual([
      'GET /api/me',
      'GET /api/demo',
      'POST /api/demo',
      'GET /api/me',
    ])
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      'This browser did not keep the sign-in. Allow cookies for this site and try again.',
    )
    expect(start(host)?.getAttribute('aria-disabled')).toBe('false')
  })

  it.each([
    ['a 502', () => Promise.resolve(new Response('', { status: 502 }))],
    ['a network error', () => Promise.reject(new TypeError('Failed to fetch'))],
  ])(
    'says that the visit started and to reload, where its account gets %s',
    async (_, account) => {
      const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
      demoServer(demo)
      const host = await showAt()
      const answering = globalThis.fetch
      vi.stubGlobal('fetch', async (input: string, init?: RequestInit) =>
        input === '/api/me' ? account() : answering(input, init),
      )
      await act(async () => {
        start(host)?.click()
      })
      await settle()
      expect(host.querySelector('[role="alert"]')?.textContent).toBe(
        'The visit started, but the library could not be read. Reload the page.',
      )
      expect(start(host)?.getAttribute('aria-disabled')).toBe('false')
      logged.mockRestore()
    },
  )

  it('says nothing on the name and password form where the account is still refused', async () => {
    demoServer(() => Promise.resolve(Response.json({ open: false })))
    const host = await showAt()
    const answering = globalThis.fetch
    vi.stubGlobal('fetch', async (input: string, init?: RequestInit) =>
      input === '/api/session'
        ? new Response(null, { status: 204 })
        : answering(input, init),
    )
    await signIn(host)
    expect(form(host)).not.toBeNull()
    expect(host.querySelector('[role="alert"]')).toBeNull()
  })

  it.each([
    { account: 'a 502', open: true },
    { account: 'a 502', open: false },
    { account: 'a network error', open: true },
    { account: 'a network error', open: false },
  ])(
    'asks whether this is a demo where the account gets $account, and draws that page: open $open',
    async ({ account, open }) => {
      const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
      const fetchMock = vi.fn(async (input: string) => {
        if (input === '/api/demo') return Response.json({ open })
        if (account === 'a 502') return new Response('', { status: 502 })
        throw new TypeError('Failed to fetch')
      })
      vi.stubGlobal('fetch', fetchMock)
      const host = await showAt()
      expect(start(host) !== undefined).toBe(open)
      expect(form(host) !== null).toBe(!open)
      expect(fetchMock.mock.calls.map(([input]) => input)).toEqual([
        '/api/me',
        '/api/demo',
      ])
      logged.mockRestore()
    },
  )

  it.each([
    ['a 502', () => Promise.resolve(new Response('', { status: 502 }))],
    ['a network error', () => Promise.reject(new TypeError('Failed to fetch'))],
  ])(
    'draws the demo’s page where the demo question gets %s once, then an answer',
    async (_, first) => {
      let answers = 0
      const { calls } = demoServer(() => {
        answers += 1
        return answers === 1 ? first() : demo()
      })
      const host = await showAt()
      expect(start(host)).toBeDefined()
      expect(form(host)).toBeNull()
      expect(asked(calls)).toHaveLength(2)
    },
  )

  it('draws the form at /?sign-in, starts no visit there, and signing in lands on /', async () => {
    const { calls } = demoServer(demo)
    const host = await showAt('/?sign-in')
    expect(form(host)).not.toBeNull()
    expect(calls).toEqual(['GET /api/me', 'GET /api/demo'])

    await signIn(host)
    expect(guarded(host)).toBe('7/true')
    expect(address).toBe('/')
  })

  /**
   * `seen` has the router's address and the browser's at each of the guarded
   * page's renders and effects: a page drawn with the query still there can
   * write it back, as a reader's Back record does.
   */
  it('takes only sign-in out of the address, by replacing its history entry, before what it guards is drawn', async () => {
    const seen: string[] = []
    function Guarded() {
      const { pathname, search, hash, state } = useLocation()
      const drawnAt = `${pathname}${search}${hash} ${state}`
      seen.push(`drawn ${drawnAt}`)
      useLayoutEffect(() => {
        const { pathname, search, hash } = window.location
        seen.push(`browser ${pathname}${search}${hash}`)
      })
      return <p data-testid="who">in</p>
    }
    demoServer(demo)
    const before = window.history.length
    window.history.replaceState(
      { usr: 'kept', key: 'one', idx: 0 },
      '',
      '/series/2?show=unread&sign-in#part',
    )
    onTestFinished(() => window.history.replaceState(null, '', '/'))
    const host = mount(
      <StrictMode>
        <BrowserRouter>
          <Gate>
            <Guarded />
          </Gate>
        </BrowserRouter>
      </StrictMode>,
    )
    await settle()
    await signIn(host)
    expect(guarded(host)).toBe('in')
    expect(new Set(seen)).toEqual(
      new Set([
        'drawn /series/2?show=unread#part kept',
        'browser /series/2?show=unread#part',
      ]),
    )
    expect(window.history.length).toBe(before)
  })

  it.each([401, 500])(
    'keeps the form and its address where the account answers %i after signing in',
    async (status) => {
      const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
      demoServer(demo)
      const host = await showAt('/?sign-in')
      const answering = globalThis.fetch
      vi.stubGlobal('fetch', async (input: string, init?: RequestInit) =>
        input === '/api/me'
          ? new Response('', { status })
          : answering(input, init),
      )
      await signIn(host)
      expect(form(host)).not.toBeNull()
      expect(address).toBe('/?sign-in')
      logged.mockRestore()
    },
  )

  it.each([ADMIN, VISITOR])(
    'opens what it guards at /?sign-in for account $user_id, already signed in',
    async (who) => {
      const { calls } = demoServer(demo, who)
      const host = await showAt('/?sign-in')
      expect(guarded(host)).toBe(`${who.user_id}/${who.admin}`)
      expect(address).toBe('/?sign-in')
      expect(calls).toEqual(['GET /api/me', 'GET /api/demo'])
    },
  )

  it('draws the form for a visitor signed out at /?sign-in', async () => {
    demoServer(demo, VISITOR)
    const host = await showAt('/?sign-in')
    await click(host, 'sign-out')
    expect(form(host)).not.toBeNull()
    expect(start(host)).toBeUndefined()
  })

  it('is the same with sign-in in the address as without on a server that is no demo', async () => {
    const pages: string[] = []
    for (const from of ['/', '/?sign-in']) {
      demoServer(() => Promise.resolve(Response.json({ open: false })))
      const host = await showAt(from)
      expect(form(host)).not.toBeNull()
      pages.push(host.innerHTML)
      await signIn(host)
      expect(guarded(host)).toBe('7/true')
      expect(address).toBe(from)
    }
    expect(pages[1]).toBe(pages[0])
  })

  it('offers a visitor who signs out another visit, without asking the server again', async () => {
    const { calls } = demoServer(
      () => Promise.resolve(Response.json({ open: false })),
      VISITOR,
    )
    const host = await showAt()
    expect(guarded(host)).toBe('9/false')
    await click(host, 'sign-out')
    expect(start(host)).toBeDefined()
    expect(form(host)).toBeNull()
    expect(asked(calls)).toHaveLength(1)
  })

  it.each<[string, boolean, () => Promise<Response>]>([
    ['open', true, demo],
    ['closed', false, () => Promise.resolve(Response.json({ open: false }))],
    ['a 502', true, () => Promise.resolve(new Response('', { status: 502 }))],
    [
      'a network error',
      true,
      () => Promise.reject(new TypeError('Failed to fetch')),
    ],
  ])(
    'asks again whether this is a demo where a visitor’s request gets a 401, and at %s offers a visit: %s',
    async (_, offers, answer) => {
      const { calls, revoke } = demoServer(answer, VISITOR)
      const host = await showAt()
      const before = asked(calls).length
      revoke()
      await click(host, 'call')
      expect(start(host) !== undefined).toBe(offers)
      expect(form(host) !== null).toBe(!offers)
      expect(guarded(host)).toBeUndefined()
      expect(asked(calls)).toHaveLength(before + 1)
    },
  )

  it('keeps a visit started before the server said that the last demo had ended', async () => {
    const answer = deferred<Response>()
    const { revoke } = demoServer(() => answer.promise, VISITOR)
    const host = await showAt()
    revoke()
    await click(host, 'call')
    await act(async () => {
      start(host)?.click()
    })
    await settle()
    expect(guarded(host)).toBe('9/false')

    answer.resolve(Response.json({ open: false }))
    await settle()
    expect(guarded(host)).toBe('9/false')
  })

  // One `act` for both answers, since it draws what they set only as it ends:
  // the second lands with the account read and the sign-in page still up.
  it.each([true, false])(
    'keeps whoever has just signed in where the server says only then whether it is a demo: open %s',
    async (open) => {
      const answer = deferred<Response>()
      const { revoke } = demoServer(() => answer.promise, VISITOR)
      const host = await showAt()
      revoke()
      await click(host, 'call')
      expect(start(host)).toBeDefined()
      const turn = () => new Promise((resolve) => setTimeout(resolve, 0))
      await act(async () => {
        start(host)?.click()
        await turn()
        answer.resolve(Response.json({ open }))
        await turn()
      })
      expect(guarded(host)).toBe('9/false')
    },
  )

  describe.each([
    ['named by its page', ADMIN],
    ['read as the page loaded', undefined],
  ])('for an ordinary account %s', (_, seeded) => {
    it.each(['sign-out', 'call'])(
      'offers a visit once it is signed out by %s, as to a new arrival',
      async (ends) => {
        const { revoke } = demoServer(demo, ADMIN)
        const host = await showAt('/', seeded)
        expect(guarded(host)).toBe('7/true')
        revoke()
        await click(host, ends)
        expect(guarded(host)).toBeUndefined()
        expect(start(host)).toBeDefined()
        expect(form(host)).toBeNull()
      },
    )

    it('draws the form at /?sign-in once it is signed out', async () => {
      demoServer(demo, ADMIN)
      const host = await showAt('/?sign-in', seeded)
      await click(host, 'sign-out')
      expect(form(host)).not.toBeNull()
      expect(start(host)).toBeUndefined()
    })

    it.each<[string, () => Promise<Response>]>([
      ['no', () => Promise.resolve(Response.json({ open: false }))],
      ['a 502', () => Promise.resolve(new Response('', { status: 502 }))],
      ['nothing yet', () => new Promise(() => {})],
    ])(
      'draws the form at once where the demo question gets %s',
      async (_, answer) => {
        demoServer(answer, ADMIN)
        const host = await showAt('/', seeded)
        await click(host, 'sign-out')
        expect(form(host)).not.toBeNull()
        expect(start(host)).toBeUndefined()
      },
    )
  })

  it('asks nothing on a page that named its account, and one question as it signs out', async () => {
    const { calls } = demoServer(
      () => Promise.resolve(Response.json({ open: false })),
      ADMIN,
    )
    const host = await showAt('/', ADMIN)
    expect(calls).toEqual([])
    await click(host, 'sign-out')
    expect(calls).toEqual(['GET /api/demo'])
  })

  it('asks nothing more as an account signs out of a server that said it is no demo', async () => {
    const { calls } = demoServer(
      () => Promise.resolve(Response.json({ open: false })),
      ADMIN,
    )
    const host = await showAt()
    await click(host, 'sign-out')
    expect(form(host)).not.toBeNull()
    expect(calls).toEqual(['GET /api/me', 'GET /api/demo'])
  })

  it('leaves the form an account signed out to, where the server says after a second that it is a demo', async () => {
    const answer = deferred<Response>()
    demoServer(() => answer.promise, ADMIN)
    const host = await showAt('/', ADMIN)
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    onTestFinished(() => {
      vi.useRealTimers()
    })
    const pass = (ms: number) =>
      act(async () => {
        await vi.advanceTimersByTimeAsync(ms)
      })
    act(() =>
      host.querySelector<HTMLElement>('[data-testid="sign-out"]')?.click(),
    )
    expect(form(host)).not.toBeNull()
    await pass(1100)
    answer.resolve(Response.json({ open: true }))
    await pass(0)
    expect(form(host)).not.toBeNull()
    expect(start(host)).toBeUndefined()
  })

  it('draws the form for an ordinary account refused by a demo that has ended', async () => {
    let open = true
    const { revoke } = demoServer(
      () => Promise.resolve(Response.json({ open })),
      ADMIN,
    )
    const host = await showAt()
    open = false
    revoke()
    await click(host, 'call')
    expect(form(host)).not.toBeNull()

    // And from then on, with no page load between.
    await signIn(host)
    await click(host, 'sign-out')
    expect(form(host)).not.toBeNull()
    expect(start(host)).toBeUndefined()
  })
})
