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
import { settleUntil } from './support/async'

vi.mock('../src/App', () => ({ default: () => <div data-testid="reader" /> }))

afterEach(() => {
  vi.unstubAllGlobals()
  document.body.innerHTML = ''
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
})
