import { describe, expect, it } from 'vitest'
import { createMatchCache, type MatchPair } from '../../src/pageMatch/cache'
import type { Measurement } from '../../src/pageMatch/matcher'
import { createMeasurer, type MatchJob } from '../../src/pageMatch/measurer'

const AA = 'aa'.repeat(32)
const BB = 'bb'.repeat(32)

const job = (page: number): MatchJob => ({
  pair: { a: { sha256: AA, page }, b: { sha256: BB, page } },
  a: `a${page}`,
  b: `b${page}`,
})

const matched: Measurement = {
  kind: 'matched',
  score: 0.8,
  s: 1.1,
  dx: 0.01,
  dy: 0.02,
  aspectA: 0.7,
  aspectB: 0.72,
}

interface Call {
  a: string
  b: string
  resolve(m: Measurement): void
  reject(e: Error): void
}

function rig(cache = createMatchCache(() => undefined)) {
  const calls: Call[] = []
  const measurer = createMeasurer(
    cache,
    (a, b) =>
      new Promise<Measurement>((resolve, reject) => {
        calls.push({ a, b, resolve, reject })
      }),
  )
  return { cache, calls, measurer }
}

/** A store two caches share, as two tabs of the reader share `localStorage`. */
function sharedStore(): Storage {
  const items = new Map<string, string>()
  return {
    get length() {
      return items.size
    },
    clear: () => items.clear(),
    getItem: (key) => items.get(key) ?? null,
    key: (index) => [...items.keys()][index] ?? null,
    removeItem: (key) => {
      items.delete(key)
    },
    setItem: (key, value) => {
      items.set(key, value)
    },
  }
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 0))
const never = () => false

describe('createMeasurer', () => {
  it('measures one pair at a time', async () => {
    const { calls, measurer } = rig()
    measurer.ahead([job(1), job(2)], never)
    void measurer.ensure(job(9))
    measurer.ahead([job(1), job(2)], never)
    expect(calls).toHaveLength(1)
    calls[0].resolve(matched)
    await settle()
    expect(calls).toHaveLength(2)
    expect(calls[1].a).toBe('a9')
  })

  it('skips a pair the cache holds, either way round', async () => {
    const { cache, calls, measurer } = rig()
    const flipped = job(1)
    const reversed: MatchPair = { a: flipped.pair.b, b: flipped.pair.a }
    cache.put(reversed, matched)
    measurer.ahead([job(1), job(2)], never)
    expect(calls).toHaveLength(1)
    expect(calls[0].a).toBe('a2')
  })

  it('drops the rest of a window once it is stale', async () => {
    const { calls, measurer } = rig()
    let stale = false
    measurer.ahead([job(1), job(2), job(3)], () => stale)
    stale = true
    calls[0].resolve(matched)
    await settle()
    expect(calls).toHaveLength(1)
  })

  it('a later window replaces the jobs not yet started', async () => {
    const { calls, measurer } = rig()
    measurer.ahead([job(1), job(2)], never)
    measurer.ahead([job(5)], never)
    calls[0].resolve(matched)
    await settle()
    expect(calls.map((c) => c.a)).toEqual(['a1', 'a5'])
  })

  it('ensure goes ahead of the window', async () => {
    const { calls, measurer } = rig()
    measurer.ahead([job(1), job(2)], never)
    const asked = measurer.ensure(job(9))
    calls[0].resolve(matched)
    await settle()
    expect(calls[1].a).toBe('a9')
    calls[1].resolve(matched)
    await asked
  })

  it('ensure joins the pair being measured', async () => {
    const { calls, measurer } = rig()
    measurer.ahead([job(1)], never)
    let done = false
    const asked = measurer.ensure(job(1)).then(() => {
      done = true
    })
    expect(calls).toHaveLength(1)
    await settle()
    expect(done).toBe(false)
    calls[0].resolve(matched)
    await asked
    expect(done).toBe(true)
    expect(calls).toHaveLength(1)
  })

  it('ensure settles at once for a cached pair', async () => {
    const { cache, calls, measurer } = rig()
    cache.put(job(1).pair, matched)
    await measurer.ensure(job(1))
    expect(calls).toHaveLength(0)
  })

  it('stores what it measured', async () => {
    const { cache, calls, measurer } = rig()
    const asked = measurer.ensure(job(1))
    calls[0].resolve(matched)
    await asked
    expect(cache.get(job(1).pair)).toEqual(matched)
  })

  it('a cache that throws does not strand the job or its waiters', async () => {
    const { cache, calls, measurer } = rig()
    cache.put = () => {
      throw new Error('storage gone')
    }
    const asked = measurer.ensure(job(1))
    measurer.ahead([job(2)], never)
    calls[0].resolve(matched)
    await asked
    await settle()
    expect(calls).toHaveLength(2)
  })

  it('a pair another tab stores while it waits its turn settles unmeasured', async () => {
    const store = sharedStore()
    const { calls, measurer } = rig(createMatchCache(() => store))
    const otherTab = createMatchCache(() => store)
    void measurer.ensure(job(1))
    let stored = false
    void measurer.ensure(job(2)).then(() => {
      stored = true
    })
    const third = measurer.ensure(job(3))
    otherTab.put(job(2).pair, matched)
    calls[0].resolve(matched)
    await settle()
    expect(stored).toBe(true)
    expect(calls.map((c) => c.a)).toEqual(['a1', 'a3'])
    calls[1].resolve(matched)
    await third
  })

  it('a failed pair is not tried again, and its waiters are released', async () => {
    const { calls, measurer } = rig()
    const asked = measurer.ensure(job(1))
    calls[0].reject(new Error('no decode'))
    await asked
    measurer.ahead([job(1)], never)
    await measurer.ensure(job(1))
    expect(calls).toHaveLength(1)
  })
})
