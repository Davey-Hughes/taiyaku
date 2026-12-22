/**
 * The Library view's reads: the address each names, the client call it
 * makes through the module a test mocks, its wait for the progress saves and
 * that wait's bound, and the prefixes that cover them.
 */
import { afterEach, describe, expect, it, type Mock, vi } from 'vitest'
import {
  OPENING_SAVE_WAIT_MS,
  progressSaved,
  progressSavesOut,
  putProgress,
} from '../src/api'
import * as library from '../src/library'
import {
  ACCEPTED_PROPOSALS,
  gridRead,
  homeRead,
  invalidateLibraryViews,
  invalidateLibraryViewsExcept,
  LIBRARY_VIEWS,
  libraryReads,
  OPEN_PROPOSALS,
  PROPOSALS_PREFIX,
  proposalFilterOf,
  SPLIT_EDITIONS,
  searchRead,
  seriesPageRead,
  seriesRead,
  workCurationRead,
} from '../src/pageReads'
import {
  emptyReads,
  entryOf,
  type Read,
  readSet,
  subscribe,
} from '../src/reads'
import { SCAN_END_HOLD_MS } from '../src/scanFeed'
import { deferred } from './support/async'
import { address, keptSplitEditions } from './support/reads'

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  grid: vi.fn(),
  home: vi.fn(),
  oneSeries: vi.fn(),
  search: vi.fn(),
}))

const subscriptions: (() => void)[] = []
/**
 * The progress saves a test holds: answered after it, so one a failing test
 * left out is not one the next test's reads wait for.
 */
const held: ReturnType<typeof deferred<Response>>[] = []

afterEach(async () => {
  vi.useRealTimers()
  for (const off of subscriptions.splice(0)) off()
  for (const save of held.splice(0)) {
    save.resolve(new Response(null, { status: 204 }))
  }
  await progressSaved()
  await landed()
  emptyReads()
  vi.unstubAllGlobals()
  vi.resetAllMocks()
})

/** Lets every request already settled run its handlers. */
const landed = () => new Promise((resolve) => setTimeout(resolve, 0))

/** Answers every `fetch` with a response held open in `held`. */
function holdEveryFetch() {
  vi.stubGlobal(
    'fetch',
    vi.fn(() => {
      const answer = deferred<Response>()
      held.push(answer)
      return answer.promise
    }),
  )
}

/** The client functions the four reads call, mocked above. */
const clients = {
  grid: library.grid,
  home: library.home,
  oneSeries: library.oneSeries,
  search: library.search,
}

type Client = keyof typeof clients

/** The mocked client function, untyped: the table mixes four signatures. */
const mocked = (client: Client) =>
  clients[client] as unknown as Mock<(...args: unknown[]) => Promise<unknown>>

function clientArgs(f: { client: Client; args: readonly unknown[] }) {
  return f.client === 'grid' || f.client === 'home'
    ? [...f.args, expect.any(Function)]
    : f.args
}

/** Each factory, the client function it calls, and that call's arguments. */
const factories: readonly {
  name: string
  read: () => Read<unknown>
  address: string
  client: Client
  args: readonly unknown[]
}[] = [
  {
    name: 'gridRead({ library: 2 })',
    read: () => gridRead({ library: 2 }),
    address: '/api/library/series?library=2',
    client: 'grid',
    args: [{ library: 2 }],
  },
  {
    name: 'gridRead({ group: 3 })',
    read: () => gridRead({ group: 3 }),
    address: '/api/library/series?group=3',
    client: 'grid',
    args: [{ group: 3 }],
  },
  {
    name: 'gridRead(undefined)',
    read: () => gridRead(undefined),
    address: '/api/library/series',
    client: 'grid',
    args: [undefined],
  },
  {
    name: 'homeRead({ library: 2 })',
    read: () => homeRead({ library: 2 }),
    address: '/api/library/home?library=2',
    client: 'home',
    args: [{ library: 2 }],
  },
  {
    name: 'homeRead({ group: 3 })',
    read: () => homeRead({ group: 3 }),
    address: '/api/library/home?group=3',
    client: 'home',
    args: [{ group: 3 }],
  },
  {
    name: 'homeRead(undefined)',
    read: () => homeRead(undefined),
    address: '/api/library/home',
    client: 'home',
    args: [undefined],
  },
  {
    name: 'seriesRead(17, { library: 2 })',
    read: () => seriesRead(17, { library: 2 }),
    address: '/api/library/series/17?library=2',
    client: 'oneSeries',
    args: [17, { library: 2 }],
  },
  {
    name: 'seriesRead(17, { group: 3 })',
    read: () => seriesRead(17, { group: 3 }),
    address: '/api/library/series/17?group=3',
    client: 'oneSeries',
    args: [17, { group: 3 }],
  },
  {
    name: 'seriesRead(17)',
    read: () => seriesRead(17),
    address: '/api/library/series/17',
    client: 'oneSeries',
    args: [17, undefined],
  },
  {
    name: "searchRead('a b&c', { library: 2 })",
    read: () => searchRead('a b&c', { library: 2 }),
    address: '/api/library/search?q=a%20b%26c&library=2',
    client: 'search',
    args: ['a b&c', { library: 2 }],
  },
  {
    name: "searchRead('a b&c', { group: 3 })",
    read: () => searchRead('a b&c', { group: 3 }),
    address: '/api/library/search?q=a%20b%26c&group=3',
    client: 'search',
    args: ['a b&c', { group: 3 }],
  },
  {
    name: "searchRead('a', undefined)",
    read: () => searchRead('a', undefined),
    address: '/api/library/search?q=a',
    client: 'search',
    args: ['a', undefined],
  },
]

describe('the Library view’s reads', () => {
  it.each(factories)(
    '$name names the address its client function sends',
    async (f) => {
      const actual =
        await vi.importActual<typeof import('../src/library')>('../src/library')
      const sent: string[] = []
      vi.stubGlobal(
        'fetch',
        vi.fn((url: string) => {
          sent.push(url)
          return Promise.resolve(new Response('{}', { status: 200 }))
        }),
      )
      const real = {
        grid: actual.grid,
        home: actual.home,
        oneSeries: actual.oneSeries,
        search: actual.search,
      }[f.client] as (...args: unknown[]) => Promise<unknown>
      await real(...f.args)
      expect(sent).toEqual([f.address])
      expect(f.read().address).toBe(f.address)
    },
  )

  it.each(factories)(
    '$name calls its client function only once a progress save sent before it has settled, within the bound',
    async (f) => {
      holdEveryFetch()
      const sent = putProgress('w', { edition: 'raw', slot: 1 })
      const answer = { from: f.name }
      mocked(f.client).mockResolvedValue(answer)

      const got = f.read().fetch(() => true)
      await landed()
      expect(mocked(f.client)).not.toHaveBeenCalled()

      held[0].resolve(new Response(null, { status: 204 }))
      await sent
      await landed()
      expect(mocked(f.client)).toHaveBeenCalledOnce()
      await expect(got).resolves.toBe(answer)
      expect(mocked(f.client)).toHaveBeenCalledOnce()
      expect(mocked(f.client)).toHaveBeenCalledWith(...clientArgs(f))
    },
  )

  // The save is held past the bound and answered only once the read has
  // answered, so the case sees what its late landing does.
  it.each(factories)(
    '$name calls its client function at OPENING_SAVE_WAIT_MS though a progress save sent before it is still out, and not again when the save lands',
    async (f) => {
      holdEveryFetch()
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      void putProgress('w', { edition: 'raw', slot: 1 })
      const answer = { from: f.name }
      mocked(f.client).mockResolvedValue(answer)
      subscriptions.push(subscribe(f.read().address, () => undefined))

      const read = readSet([f.read()])
      await vi.advanceTimersByTimeAsync(OPENING_SAVE_WAIT_MS - 1)
      expect(mocked(f.client)).not.toHaveBeenCalled()

      await vi.advanceTimersByTimeAsync(1)
      expect(mocked(f.client)).toHaveBeenCalledOnce()
      expect(mocked(f.client)).toHaveBeenCalledWith(...clientArgs(f))
      await read
      expect(entryOf(f.read())?.answer).toBe(answer)
      expect(progressSavesOut()).toBe(1)

      held[0].resolve(new Response(null, { status: 204 }))
      await progressSaved()
      await vi.advanceTimersByTimeAsync(0)
      expect(mocked(f.client)).toHaveBeenCalledOnce()
    },
  )

  it('waits for progress saves for less time than a scan’s end is held for its reads', () => {
    expect(OPENING_SAVE_WAIT_MS).toBeLessThan(SCAN_END_HOLD_MS)
  })

  it('keeps a series opened from a library apart from the same series of every library', async () => {
    vi.mocked(library.oneSeries).mockImplementation((_id, narrowed) =>
      Promise.resolve({ from: narrowed ?? 'every' } as unknown as Awaited<
        ReturnType<typeof library.oneSeries>
      >),
    )
    await readSet([seriesRead(17, { library: 2 }), seriesRead(17)])
    expect(entryOf(seriesRead(17, { library: 2 }))?.answer).toEqual({
      from: { library: 2 },
    })
    expect(entryOf(seriesRead(17))?.answer).toEqual({ from: 'every' })
  })

  it('addresses a group’s grid and home lists, a series opened from it and a search within it', () => {
    expect(libraryReads({ group: 3 }).map((r) => r.address)).toEqual([
      '/api/library/series?group=3',
      '/api/library/home?group=3',
    ])
    expect(seriesPageRead('12', new URLSearchParams('group=3'))?.address).toBe(
      '/api/library/series/12?group=3',
    )
    expect(searchRead('x', { group: 3 }).address).toBe(
      '/api/library/search?q=x&group=3',
    )
  })

  it('asks nothing for a series page addressed under a group and a library at once', () => {
    expect(
      seriesPageRead('12', new URLSearchParams('group=3&library=4')),
    ).toBeUndefined()
    expect(
      seriesPageRead('12', new URLSearchParams('library=4&group=3')),
    ).toBeUndefined()
  })

  it('names the four views’ prefixes', () => {
    expect(LIBRARY_VIEWS).toEqual([
      '/api/library/series',
      '/api/library/home',
      '/api/library/search',
      '/api/library/works',
    ])
  })

  it('re-reads every drawn factory address on invalidateLibraryViews, and no other address', async () => {
    for (const f of factories) {
      mocked(f.client).mockImplementation((...args) =>
        Promise.resolve({ args }),
      )
    }
    const others = ['/api/library/status', '/api/library/libraries'].map(
      (path) => address<string>(path),
    )
    const reads = [
      ...factories.map((f) => f.read()),
      ...others.map((o) => o.read),
    ]
    for (const r of reads) {
      subscriptions.push(subscribe(r.address, () => undefined))
    }
    const first = readSet(reads)
    for (const o of others) o.requests[0].resolve(o.read.address)
    await first
    /** The calls of `f`'s client function with `f`'s arguments. */
    const callsOf = (f: (typeof factories)[number]) =>
      mocked(f.client).mock.calls.filter(
        (args) =>
          JSON.stringify(args.slice(0, f.args.length)) ===
          JSON.stringify(f.args),
      ).length
    for (const f of factories) {
      expect(entryOf(f.read())?.answer, f.name).toEqual({ args: clientArgs(f) })
      expect(callsOf(f), f.name).toBe(1)
    }

    invalidateLibraryViews()
    await landed()
    for (const f of factories) expect(callsOf(f), f.name).toBe(2)
    for (const o of others) {
      expect(o.fetch, o.read.address).toHaveBeenCalledTimes(1)
      expect(entryOf(o.read)?.stale, o.read.address).toBe(false)
    }
  })

  it.each([
    ['the grid', 'the split editions'],
    ['the split editions', 'the grid'],
  ] as const)(
    'applies a drawn grid and the split editions in one step on invalidateLibraryViews, %s answering first',
    async (first, second) => {
      const grid = address<string>(gridRead({ library: 2 }).address)
      const split: ReturnType<typeof deferred<Response>>[] = []
      vi.stubGlobal(
        'fetch',
        vi.fn((input: RequestInfo | URL) => {
          if (String(input) !== SPLIT_EDITIONS.address) {
            return Promise.reject(new Error(`unexpected ${String(input)}`))
          }
          const request = deferred<Response>()
          split.push(request)
          return request.promise
        }),
      )
      /** The split editions' answer: `count` editions, ids unlike places. */
      const editions = (count: number) =>
        new Response(
          JSON.stringify({
            editions: Array.from({ length: count }, (_, i) => ({ id: 41 + i })),
          }),
          { headers: { 'content-type': 'application/json' } },
        )
      const kept = readSet([grid.read, SPLIT_EDITIONS])
      grid.requests[0].resolve('grid before')
      split[0].resolve(editions(0))
      await kept
      /** What a page drawn from both draws, each time it is told. */
      const drawn: string[] = []
      const draw = () => {
        const answer = entryOf(SPLIT_EDITIONS)?.answer as
          | { editions: unknown[] }
          | undefined
        drawn.push(`${entryOf(grid.read)?.answer} ${answer?.editions.length}`)
      }
      for (const a of [grid.read.address, SPLIT_EDITIONS.address]) {
        subscriptions.push(subscribe(a, draw))
      }
      const done = invalidateLibraryViews()
      const answer = {
        'the grid': () => grid.requests[1].resolve('grid after'),
        'the split editions': () => split[1].resolve(editions(3)),
      }
      answer[first]()
      await landed()
      answer[second]()
      await done
      expect(drawn).toEqual(['grid after 3'])
    },
  )

  it('marks the split editions kept stale on invalidateLibraryViews, sending nothing while nothing draws them', async () => {
    const split = await keptSplitEditions()
    expect(split.stale()).toBe(false)
    invalidateLibraryViews()
    await landed()
    expect(split.stale()).toBe(true)
    expect(split.sent()).toBe(1)
  })

  it.each([
    [undefined, undefined],
    ['/api/library/proposals', undefined],
    [
      '/api/library/proposals?min_score=1',
      { state: undefined, kind: undefined, showWeak: false },
    ],
    [
      '/api/library/proposals?state=bogus',
      { state: undefined, kind: undefined, showWeak: false },
    ],
    [
      OPEN_PROPOSALS.address,
      { state: 'open', kind: undefined, showWeak: false },
    ],
    [
      ACCEPTED_PROPOSALS.address,
      { state: 'accepted', kind: undefined, showWeak: false },
    ],
    [
      `${PROPOSALS_PREFIX}?kind=edition-of&state=dismissed&min_score=0`,
      { state: 'dismissed', kind: 'edition-of', showWeak: true },
    ],
  ] as const)(
    'extracts the proposal filter from %s as %o',
    (address, expected) => {
      expect(proposalFilterOf(address)).toEqual(expected)
    },
  )

  it('workCurationRead encodes slug consistently with fetchWorkCuration', async () => {
    const sent: string[] = []
    vi.stubGlobal(
      'fetch',
      vi.fn((url: string) => {
        sent.push(url)
        return Promise.resolve(
          new Response('{"slug":"bisque ♡"}', { status: 200 }),
        )
      }),
    )
    const r = workCurationRead('bisque ♡')
    expect(r.address).toBe('/api/library/works/bisque%20%E2%99%A1/curation')
    await expect(r.fetch(() => true)).resolves.toEqual({ slug: 'bisque ♡' })
    expect(sent).toEqual(['/api/library/works/bisque%20%E2%99%A1/curation'])
  })

  it('invalidates work curation reads via invalidateLibraryViews and skips re-reading the excluded work in invalidateLibraryViewsExcept', async () => {
    const counts = new Map<string, number>()
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL) => {
        const url = String(input)
        const n = (counts.get(url) ?? 0) + 1
        counts.set(url, n)
        return Promise.resolve(
          new Response(JSON.stringify({ url, n }), {
            status: 200,
            headers: { 'content-type': 'application/json' },
          }),
        )
      }),
    )

    const workA = workCurationRead('work-a')
    const workB = workCurationRead('work-b')
    const workC = workCurationRead('work-c')
    subscriptions.push(subscribe(workA.address, () => undefined))
    await readSet([workA, workB, workC, SPLIT_EDITIONS])
    expect(counts.get(workA.address)).toBe(1)
    expect(counts.get(workB.address)).toBe(1)
    expect(counts.get(workC.address)).toBe(1)
    expect(entryOf(workA)?.stale).toBe(false)
    expect(entryOf(workB)?.stale).toBe(false)

    await invalidateLibraryViews()
    expect(counts.get(workA.address)).toBe(2)
    expect(counts.get(workB.address)).toBe(1)
    expect(entryOf(workA)?.stale).toBe(false)
    expect(entryOf(workB)?.stale).toBe(true)
    expect(entryOf(SPLIT_EDITIONS)?.stale).toBe(true)

    // Re-read workB and workC, subscribe to workC (drawn), keep workB idle.
    subscriptions.push(subscribe(workC.address, () => undefined))
    await readSet([workB, workC, SPLIT_EDITIONS])
    expect(entryOf(workA)?.stale).toBe(false)
    expect(entryOf(workB)?.stale).toBe(false)
    expect(entryOf(workC)?.stale).toBe(false)
    expect(entryOf(SPLIT_EDITIONS)?.stale).toBe(false)

    const aBefore = counts.get(workA.address) ?? 0
    const bBefore = counts.get(workB.address) ?? 0
    const cBefore = counts.get(workC.address) ?? 0
    await invalidateLibraryViewsExcept(workA)
    expect(counts.get(workA.address)).toBe(aBefore)
    expect(entryOf(workA)?.stale).toBe(true)
    expect(counts.get(workB.address)).toBe(bBefore)
    expect(entryOf(workB)?.stale).toBe(true)
    expect(counts.get(workC.address)).toBe(cBefore + 1)
    expect(entryOf(workC)?.stale).toBe(false)
    expect(entryOf(SPLIT_EDITIONS)?.stale).toBe(true)
  })
})
