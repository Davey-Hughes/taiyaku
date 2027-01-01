/**
 * What `main.tsx` actually renders — the one test in this suite that mounts the
 * app rather than a piece of it.
 *
 * **`Gate.test.tsx` cannot cover this and neither can `Routes.test.tsx`.** Each
 * mounts what it is testing directly, so both would go on passing with the gate
 * removed from `main.tsx` entirely. The composition is the defect surface, so
 * the composition is what this file executes: `await import('../src/main')`
 * against a stubbed `fetch`, with only the reader replaced.
 *
 * `../src/App` is mocked for the reason `Routes.test.tsx` mocks it: `App`
 * value-imports `resolver.ts`, which value-imports `taiyaku-wasm` from a
 * gitignored directory, so a test that let it load would pass here and break CI
 * and every fresh clone. Nothing else is mocked — `Routes.tsx`, `Gate.tsx`,
 * `Library.tsx`, `library.ts` and `api.ts` all run for real, which is what makes
 * the 401 below the same 401 a browser gets.
 */
import { act } from 'react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { ABOUT } from './support/about'
import { settleUntil } from './support/async'

vi.mock('../src/App', () => ({ default: () => <div data-testid="reader" /> }))

afterEach(() => {
  vi.unstubAllGlobals()
  document.body.innerHTML = ''
  window.history.replaceState(null, '', '/')
})

it('puts the sign-in screen in front of a signed-out visitor at /', async () => {
  // Every call 401s. `Response` is real here, so `api.ts`'s `request` sees a
  // genuine `res.status === 401` and raises its own `Unauthenticated` through
  // the real `whenSignedOut` hook.
  vi.stubGlobal(
    'fetch',
    vi.fn().mockResolvedValue(new Response('', { status: 401 })),
  )
  const root = document.createElement('div')
  root.id = 'root'
  document.body.append(root)

  // `main.tsx` renders on import; there is nothing to call. `act` is what
  // flushes the effects it starts, and the awaited macrotask is what lets
  // `me()` answer — the same shape `Gate.test.tsx`'s `settle` uses.
  await act(async () => {
    await import('../src/main')
    await new Promise((resolve) => setTimeout(resolve, 0))
  })

  expect(root.querySelector('form'), 'the sign-in form').not.toBeNull()
  expect(
    root.querySelector('input[autocomplete="current-password"]'),
  ).not.toBeNull()
  // The three negatives, and they are what this guards rather than decoration:
  // the library must not be mounted, its failure banner must not be what a
  // signed-out visitor is left looking at, and the reader must not be either.
  expect(root.querySelector('.library')).toBeNull()
  expect(root.querySelector('[role="alert"]')).toBeNull()
  expect(root.querySelector('[data-testid="reader"]')).toBeNull()
})

it('opens a demo cold at /?sign-in on the form, and signs in to the library at /', async () => {
  vi.resetModules()
  let signedIn = false
  const answers: Record<string, unknown> = {
    '/api/about': ABOUT,
    '/api/library/status': {
      libraries: [],
      arrangement: [],
      restricted: false,
    },
    '/api/library/series': { series: [], unfiled: [] },
    '/api/library/home': { continuing: [], added: [], read: [] },
  }
  const requests = vi.fn(async (url: string, _init?: RequestInit) => {
    if (url === '/api/demo') return Response.json({ open: true })
    if (url === '/api/session') {
      signedIn = true
      return new Response(null, { status: 204 })
    }
    if (!signedIn) return new Response('', { status: 401 })
    if (url === '/api/me')
      return Response.json({
        user_id: 7,
        admin: false,
        can_download: true,
        can_stream: true,
        can_stamp: false,
      })
    return url in answers
      ? Response.json(answers[url])
      : new Response(null, { status: 404 })
  })
  vi.stubGlobal('fetch', requests)
  window.history.replaceState(null, '', '/?sign-in')
  const root = document.createElement('div')
  root.id = 'root'
  document.body.append(root)
  await act(async () => {
    await import('../src/main')
  })
  await settleUntil(
    'the form',
    () => root.querySelector('form') !== null,
    2_000,
  )

  const entries = window.history.length
  await act(async () => {
    root
      .querySelector('form')
      ?.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }))
  })
  await settleUntil(
    'the library',
    () => root.querySelector('#content .empty') !== null,
    2_000,
  )
  expect(location.pathname + location.search).toBe('/')
  expect(window.history.length).toBe(entries)
  // The address changes as the library opens, and it asks for nothing twice.
  expect(
    requests.mock.calls.filter(([url]) => url === '/api/library/series'),
  ).toHaveLength(1)
})

it('mounts the ordinary Account error screen when its document preload fails', async () => {
  vi.resetModules()
  vi.doMock('../src/Account', () => {
    throw new Error('Account chunk unavailable')
  })
  const logged = vi.spyOn(console, 'error').mockImplementation(() => {})
  const account = {
    user_id: 7,
    admin: false,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  }
  const status = { libraries: [], arrangement: [], restricted: true }
  const requests = vi.fn(async (url: string) => {
    if (url === '/api/me') return Response.json(account)
    if (url === '/api/about') return Response.json(ABOUT)
    if (url === '/api/library/status') return Response.json(status)
    return new Response(null, { status: 404 })
  })
  vi.stubGlobal('fetch', requests)
  window.history.replaceState(null, '', '/account')
  document.body.innerHTML =
    '<div id="root" data-protected-document hidden><main>Private Account listing</main></div>'
  const root = document.getElementById('root')!
  const previous = root.firstElementChild!
  const seed = document.createElement('script')
  seed.id = 'document-start'
  seed.type = 'application/json'
  seed.textContent = JSON.stringify({
    version: 1,
    page: 'account',
    url: '/account',
    account,
    status,
    about: ABOUT,
    presentation: {
      coverSize: 144,
      continueStrip: 'progress',
      readingProgress: true,
      seriesAndBooks: 'together',
      panel: 'button',
      alwaysShowAligned: false,
      theme: 'system',
      locale: 'en',
    },
    catalogOrigin: location.origin,
    keys: [],
    sessions: [],
    arrangement: { revision: 0, items: [] },
  })
  document.body.append(seed)
  try {
    await act(async () => {
      await import('../src/main')
    })
    await settleUntil(
      'the private Account nodes cleared',
      () => !previous.isConnected,
      2_000,
    )
    await settleUntil(
      'the ordinary chunk error',
      () => root.querySelector('main [role="alert"]') !== null,
      2_000,
    )
    expect(root.hasAttribute('data-protected-document')).toBe(false)
    expect(root.hidden).toBe(false)
    expect(seed.isConnected).toBe(false)
    expect(root.querySelector('main [role="alert"]')?.textContent).toContain(
      'This page was not loaded; reload the page to try again.',
    )
    expect(requests).toHaveBeenCalledWith('/api/me')
    expect(location.pathname).toBe('/account')
  } finally {
    logged.mockRestore()
    vi.doUnmock('../src/Account')
  }
})

// A reader's address opened directly (a reload, a bookmark, a reopened tab)
// asks for that reader's chunk as the page starts, beside the session check
// rather than once it has answered, and the gate's first render and its
// check wait on no chunk. Each case loads the entry afresh into a document
// of its own, the readers' modules mocked again for it so that a chunk
// asked for is counted and never lands, under a session check that never
// answers.
describe('a reader’s address opened directly', () => {
  /** How often each reader's chunk was asked for. */
  let asked: { app: number; book: number }

  beforeEach(() => {
    vi.resetModules()
    asked = { app: 0, book: 0 }
    const never = new Promise<never>(() => {})
    vi.doMock('../src/App', async () => {
      asked.app += 1
      return never
    })
    vi.doMock('../src/BookReader', async () => {
      asked.book += 1
      return never
    })
  })

  it.each([
    ['/read/v1', { app: 1, book: 0 }],
    ['/book/v2', { app: 0, book: 1 }],
  ])(
    'at %s, asks for its reader’s chunk while the session check is out',
    async (path, fetched) => {
      const fetch = vi.fn(
        (_input: RequestInfo | URL, _init?: RequestInit) =>
          new Promise<Response>(() => {}),
      )
      vi.stubGlobal('fetch', fetch)
      window.history.replaceState(null, '', path)
      const root = document.createElement('div')
      root.id = 'root'
      document.body.append(root)

      await act(async () => {
        await import('../src/main')
      })
      await settleUntil(
        'a reader’s chunk asked for',
        () => asked.app + asked.book > 0,
        20_000,
      )

      expect([
        asked,
        fetch.mock.calls.some(([input]) => String(input).endsWith('/api/me')),
        root.childElementCount,
      ]).toEqual([fetched, true, 0])
    },
    60_000,
  )

  // A reader link waits out a dwell before it fetches (`readerLink.ts`); an
  // address opened directly has no dwell to wait on.
  it.each([
    ['/read/v1', { app: 1, book: 0 }],
    ['/book/v2', { app: 0, book: 1 }],
  ])(
    'at %s, asks for its reader’s chunk with no timer let run',
    async (path, fetched) => {
      vi.stubGlobal('fetch', () => new Promise<Response>(() => {}))
      window.history.replaceState(null, '', path)
      const root = document.createElement('div')
      root.id = 'root'
      document.body.append(root)
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      try {
        await act(async () => {
          await import('../src/main')
        })
        await vi.dynamicImportSettled()
        expect(asked).toEqual(fetched)
      } finally {
        vi.useRealTimers()
      }
    },
    60_000,
  )
})

// WebKit runs the entry while the stylesheet linked beside it is still on its
// way, where the other engines wait for it. A screen drawn then measures and
// places itself with no style (O983), so the entry does the waiting.
describe('a stylesheet still on its way as the entry runs', () => {
  let requests: ReturnType<typeof vi.fn>
  let link: HTMLLinkElement
  let books: number

  const mounted = () =>
    requests.mock.calls.some(([input]) => String(input).endsWith('/api/me'))

  /** Runs the entry at a book's address, in a document still loading. */
  async function entered() {
    await act(async () => {
      await import('../src/main')
      await new Promise((resolve) => setTimeout(resolve, 0))
    })
  }

  beforeEach(() => {
    vi.resetModules()
    books = 0
    vi.doMock('../src/BookReader', async () => {
      books += 1
      return new Promise<never>(() => {})
    })
    requests = vi.fn(() => new Promise<Response>(() => {}))
    vi.stubGlobal('fetch', requests)
    vi.spyOn(document, 'readyState', 'get').mockReturnValue('interactive')
    window.history.replaceState(null, '', '/book/v2')
    document.body.innerHTML = '<div id="root"></div>'
    // jsdom fetches no stylesheet, so this one has no `sheet` and sends no
    // event but the test's.
    link = document.createElement('link')
    link.rel = 'stylesheet'
    link.href = '/assets/app.css'
    document.head.append(link)
  })

  afterEach(() => {
    link.remove()
    vi.restoreAllMocks()
  })

  it.each(['load', 'error'])(
    'draws nothing until its %s, and asks for the reader’s chunk meanwhile',
    async (settles) => {
      await entered()
      await settleUntil('the chunk asked for', () => books > 0, 20_000)
      expect(mounted()).toBe(false)
      await act(async () => {
        link.dispatchEvent(new Event(settles))
      })
      expect(mounted()).toBe(true)
    },
    60_000,
  )

  it('waits for every one of them', async () => {
    const second = link.cloneNode() as HTMLLinkElement
    document.head.append(second)
    try {
      await entered()
      await act(async () => {
        link.dispatchEvent(new Event('load'))
      })
      expect(mounted()).toBe(false)
      await act(async () => {
        second.dispatchEvent(new Event('load'))
      })
      expect(mounted()).toBe(true)
    } finally {
      second.remove()
    }
  }, 60_000)

  it('draws once the page has loaded, for one that never says how it ended', async () => {
    await entered()
    expect(mounted()).toBe(false)
    await act(async () => {
      window.dispatchEvent(new Event('load'))
    })
    expect(mounted()).toBe(true)
  }, 60_000)

  it('draws at once in a page already loaded', async () => {
    vi.spyOn(document, 'readyState', 'get').mockReturnValue('complete')
    await entered()
    expect(mounted()).toBe(true)
  }, 60_000)

  it('draws at once with its stylesheet in', async () => {
    Object.defineProperty(link, 'sheet', { value: new CSSStyleSheet() })
    await entered()
    expect(mounted()).toBe(true)
  }, 60_000)

  it('leaves a page the server drew as it is until then', async () => {
    const hydrateDocument = vi.fn(() => new Promise<never>(() => {}))
    vi.doMock('../src/documentStart', async (original) => ({
      ...(await original<typeof import('../src/documentStart')>()),
      takeDocumentStart: () => ({ page: 'about' }),
      hydrateDocument,
    }))
    try {
      await entered()
      expect(hydrateDocument).not.toHaveBeenCalled()
      await act(async () => {
        link.dispatchEvent(new Event('load'))
      })
      expect(hydrateDocument).toHaveBeenCalledOnce()
    } finally {
      vi.doUnmock('../src/documentStart')
    }
  }, 60_000)
})
