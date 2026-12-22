import { describe, expect, it } from 'vitest'
import {
  CACHE_PREFIX,
  correctionFor,
  createMatchCache,
  type MatchPair,
} from '../../src/pageMatch/cache'
import { invert, type Measurement } from '../../src/pageMatch/matcher'

const AA = 'aa'.repeat(32)
const BB = 'bb'.repeat(32)
const CC = 'cc'.repeat(32)
const DD = 'dd'.repeat(32)

const pair = (a: number, b: number, shaA = AA, shaB = BB): MatchPair => ({
  a: { sha256: shaA, page: a },
  b: { sha256: shaB, page: b },
})

const matched = (s: number, dx = 0, dy = 0): Measurement => ({
  kind: 'matched',
  score: 0.8,
  s,
  dx,
  dy,
  aspectA: 0.7,
  aspectB: 0.72,
})
const weak: Measurement = {
  kind: 'weak',
  score: 0.2,
  aspectA: 0.7,
  aspectB: 0.7,
}
const blank: Measurement = { kind: 'blank', aspectA: 0.7, aspectB: 0.7 }
const landscape: Measurement = { kind: 'landscape', aspectA: 1.4, aspectB: 0.7 }

class MapStorage implements Storage {
  readonly map = new Map<string, string>()
  get length(): number {
    return this.map.size
  }
  clear(): void {
    this.map.clear()
  }
  getItem(key: string): string | null {
    return this.map.get(key) ?? null
  }
  key(index: number): string | null {
    return [...this.map.keys()][index] ?? null
  }
  removeItem(key: string): void {
    this.map.delete(key)
  }
  setItem(key: string, value: string): void {
    this.map.set(key, value)
  }
  [name: string]: unknown
}

class FullStorage extends MapStorage {
  setItem(): void {
    throw new DOMException('full', 'QuotaExceededError')
  }
}

class FullOnce extends MapStorage {
  full = true
  setItem(key: string, value: string): void {
    if (this.full) {
      this.full = false
      throw new DOMException('full', 'QuotaExceededError')
    }
    super.setItem(key, value)
  }
}

class UnreadableStorage extends MapStorage {
  getItem(): string | null {
    throw new DOMException('blocked', 'SecurityError')
  }
}

/** A cache over one store, which the tests do not need to see. */
function fresh(): ReturnType<typeof createMatchCache> {
  const storage = new MapStorage()
  return createMatchCache(() => storage)
}

function near(got: Measurement | undefined, want: Measurement): void {
  expect(got?.kind).toBe(want.kind)
  if (got?.kind === 'matched' && want.kind === 'matched') {
    for (const k of ['score', 's', 'dx', 'dy', 'aspectA', 'aspectB'] as const)
      expect(got[k]).toBeCloseTo(want[k], 4)
  }
}

describe('the match cache', () => {
  it('a measurement serves both directions', () => {
    const cache = fresh()
    const m = matched(1.05, 0.01, -0.02)
    cache.put(pair(3, 4), m)
    near(cache.get(pair(3, 4)), m)
    near(cache.get(pair(4, 3, BB, AA)), invert(m))
  })

  it('keeps measurements across a reload', () => {
    const storage = new MapStorage()
    createMatchCache(() => storage).put(pair(3, 4), matched(1.05))
    near(createMatchCache(() => storage).get(pair(3, 4)), matched(1.05))
  })

  it('stores a pair of files under one key', () => {
    const storage = new MapStorage()
    const cache = createMatchCache(() => storage)
    cache.put(pair(3, 4), matched(1.05))
    cache.put(pair(4, 3, BB, AA), weak)
    expect([...storage.map.keys()].sort()).toEqual([
      `${CACHE_PREFIX}${AA}.${BB}`,
      `${CACHE_PREFIX}index`,
    ])
  })

  it('reads another matcher version as empty', () => {
    const storage = new MapStorage()
    storage.setItem(
      `${CACHE_PREFIX}${AA}.${BB}`,
      JSON.stringify({ v: 999, pages: { '3.4': [3, 0.7, 0.7] } }),
    )
    const cache = createMatchCache(() => storage)
    expect(cache.get(pair(3, 4))).toBeUndefined()
    cache.put(pair(5, 6), blank)
    expect(cache.get(pair(3, 4))).toBeUndefined()
    expect(cache.get(pair(5, 6))?.kind).toBe('blank')
  })

  it('reads an unparseable value as empty', () => {
    const storage = new MapStorage()
    storage.setItem(`${CACHE_PREFIX}${AA}.${BB}`, '{nope')
    storage.setItem(`${CACHE_PREFIX}index`, '[[')
    const cache = createMatchCache(() => storage)
    expect(cache.get(pair(3, 4))).toBeUndefined()
    cache.put(pair(3, 4), blank)
    expect(cache.get(pair(3, 4))?.kind).toBe('blank')
  })

  it('reads as empty when the store throws on read', () => {
    const cache = createMatchCache(() => new UnreadableStorage())
    expect(cache.get(pair(3, 4))).toBeUndefined()
    expect(cache.typical(pair(3, 4))).toBeUndefined()
  })

  it('sees what another tab wrote and what a clear removed', () => {
    const storage = new MapStorage()
    const cache = createMatchCache(() => storage)
    cache.put(pair(3, 4), blank)
    storage.clear()
    expect(cache.get(pair(3, 4))).toBeUndefined()
  })

  it('drops the least recently used pair of files', () => {
    const limits = { filePairs: 2, pagesPerFilePair: 3 }
    const keyOf = (sha: string): string => `${CACHE_PREFIX}${AA}.${sha}`

    const plain = new MapStorage()
    const a = createMatchCache(() => plain, limits)
    a.put(pair(1, 1, AA, BB), blank)
    a.put(pair(1, 1, AA, CC), blank)
    a.put(pair(1, 1, AA, DD), blank)
    expect(plain.map.has(keyOf(BB))).toBe(false)
    expect(plain.map.has(keyOf(CC))).toBe(true)
    expect(plain.map.has(keyOf(DD))).toBe(true)

    const used = new MapStorage()
    const b = createMatchCache(() => used, limits)
    b.put(pair(1, 1, AA, BB), blank)
    b.put(pair(1, 1, AA, CC), blank)
    b.get(pair(1, 1, AA, BB))
    b.put(pair(1, 1, AA, DD), blank)
    expect(used.map.has(keyOf(BB))).toBe(true)
    expect(used.map.has(keyOf(CC))).toBe(false)
  })

  it('drops the oldest pages of a pair of files', () => {
    const storage = new MapStorage()
    const cache = createMatchCache(() => storage, {
      filePairs: 2,
      pagesPerFilePair: 3,
    })
    for (const p of [1, 2, 3, 4]) cache.put(pair(p, p), blank)
    expect(cache.get(pair(1, 1))).toBeUndefined()
    for (const p of [2, 3, 4]) expect(cache.get(pair(p, p))?.kind).toBe('blank')
  })

  it("a quota error drops the stored pairs and keeps this session's", () => {
    const storage = new FullStorage()
    storage.map.set(`${CACHE_PREFIX}${AA}.${CC}`, '{}')
    storage.map.set(`${CACHE_PREFIX}index`, '[]')
    storage.map.set('taiyaku.prefs.layout', '{}')
    const cache = createMatchCache(() => storage)
    cache.put(pair(3, 4), matched(1.05))
    expect(
      [...storage.map.keys()].filter((k) => k.startsWith(CACHE_PREFIX)),
    ).toEqual([])
    expect(storage.map.has('taiyaku.prefs.layout')).toBe(true)
    near(cache.get(pair(3, 4)), matched(1.05))
    expect(cache.typical(pair(3, 4))?.s).toBeCloseTo(1.05, 4)
  })

  it('stores again after a quota error once the store has room', () => {
    const storage = new FullOnce()
    const cache = createMatchCache(() => storage)
    cache.put(pair(3, 4), matched(1.05))
    expect(storage.map.size).toBe(0)
    cache.put(pair(5, 6), blank)
    expect(storage.map.has(`${CACHE_PREFIX}${AA}.${BB}`)).toBe(true)
    expect(cache.get(pair(5, 6))?.kind).toBe('blank')
    // Once stored, the store answers again, so a clear is seen.
    storage.clear()
    expect(cache.get(pair(5, 6))).toBeUndefined()
  })

  it('evicts when the index is missing, from the keys it finds', () => {
    const storage = new MapStorage()
    const limits = { filePairs: 2, pagesPerFilePair: 3 }
    const cache = createMatchCache(() => storage, limits)
    cache.put(pair(1, 1, AA, BB), blank)
    cache.put(pair(1, 1, AA, CC), blank)
    storage.removeItem(`${CACHE_PREFIX}index`)
    cache.put(pair(1, 1, AA, DD), blank)
    const data = [...storage.map.keys()].filter(
      (k) => k.startsWith(CACHE_PREFIX) && k !== `${CACHE_PREFIX}index`,
    )
    expect(data.length).toBe(2)
    expect(data).toContain(`${CACHE_PREFIX}${AA}.${DD}`)
  })

  it("evicts a pair stored but missing from the index, as another tab's write can leave one", () => {
    const storage = new MapStorage()
    const limits = { filePairs: 2, pagesPerFilePair: 3 }
    const cache = createMatchCache(() => storage, limits)
    cache.put(pair(1, 1, AA, BB), blank)
    // Another tab's pair, left out of the index this tab wrote over it.
    const theirs = `${CACHE_PREFIX}${AA}.${CC}`
    storage.setItem(
      theirs,
      storage.getItem(`${CACHE_PREFIX}${AA}.${BB}`) as string,
    )
    cache.put(pair(1, 1, AA, DD), blank)
    const data = [...storage.map.keys()].filter(
      (k) => k.startsWith(CACHE_PREFIX) && k !== `${CACHE_PREFIX}index`,
    )
    expect(data.sort()).toEqual([
      `${CACHE_PREFIX}${AA}.${BB}`,
      `${CACHE_PREFIX}${AA}.${DD}`,
    ])
  })

  it('works with no store', () => {
    const cache = createMatchCache(() => undefined)
    cache.put(pair(3, 4), matched(1.05))
    near(cache.get(pair(3, 4)), matched(1.05))
  })

  it('the typical scale is the median of the matched pages of that pair of files', () => {
    const cache = fresh()
    cache.put(pair(1, 1), matched(1.02))
    cache.put(pair(2, 2), matched(1.04))
    cache.put(pair(3, 3), matched(1.1))
    cache.put(pair(4, 4), weak)
    cache.put(pair(5, 5), blank)
    expect(cache.typical(pair(9, 9))?.s).toBeCloseTo(1.04, 4)
    cache.put(pair(6, 6), matched(1.06))
    expect(cache.typical(pair(9, 9))?.s).toBeCloseTo(1.06, 4)
  })

  it('the typical shift comes from pages on the same side', () => {
    const cache = fresh()
    cache.put(pair(2, 2), matched(1, 0.01, 0.02))
    cache.put(pair(4, 4), matched(1, 0.012, 0.03))
    cache.put(pair(3, 3), matched(1, -0.01, -0.02))
    cache.put(pair(5, 5), matched(1, -0.008, -0.01))
    const even = cache.typical(pair(6, 6))
    const odd = cache.typical(pair(7, 7))
    expect(even?.dx).toBeCloseTo(0.012, 4)
    expect(even?.dy).toBeCloseTo(0.03, 4)
    expect(odd?.dx).toBeCloseTo(-0.008, 4)
    expect(odd?.dy).toBeCloseTo(-0.01, 4)

    const lone = fresh()
    lone.put(pair(2, 2), matched(1.03, 0.01, 0.02))
    expect(lone.typical(pair(7, 7))).toMatchObject({ dx: 0, dy: 0 })
  })

  it('the typical correction is oriented to the pair asked', () => {
    const cache = fresh()
    const m = matched(1.25, 0.02, -0.04)
    cache.put(pair(2, 3), m)
    const back = invert(m)
    const fit = cache.typical(pair(5, 4, BB, AA))
    expect(back.kind === 'matched' && fit?.s).toBeCloseTo(
      back.kind === 'matched' ? back.s : 0,
      4,
    )
    // b's page 3 is odd, so page 5 shares its side.
    expect(fit?.dx).toBeCloseTo(back.kind === 'matched' ? back.dx : 0, 4)
    expect(fit?.dy).toBeCloseTo(back.kind === 'matched' ? back.dy : 0, 4)
    expect(cache.typical(pair(4, 4, BB, AA))).toMatchObject({ dx: 0, dy: 0 })
  })

  it('another pair of files does not count', () => {
    const cache = fresh()
    cache.put(pair(1, 1, AA, CC), matched(1.2))
    expect(cache.typical(pair(2, 2))).toBeUndefined()
  })

  it('there is no typical correction before a page has matched', () => {
    const cache = fresh()
    expect(cache.typical(pair(2, 2))).toBeUndefined()
    cache.put(pair(1, 1), weak)
    expect(cache.typical(pair(2, 2))).toBeUndefined()
  })
})

describe('correctionFor', () => {
  it('gives a matched pair its own correction', () => {
    const cache = fresh()
    cache.put(pair(1, 1), matched(1.1, 0.02, 0.03))
    cache.put(pair(2, 2), matched(1.01, 0.1, 0.1))
    expect(correctionFor(cache, pair(1, 1))).toEqual({
      s: 1.1,
      dx: 0.02,
      dy: 0.03,
      aspectA: 0.7,
    })
  })

  it('gives a weak, blank or unmeasured pair the typical correction, or none', () => {
    const cache = fresh()
    expect(correctionFor(cache, pair(2, 2))).toBeUndefined()
    cache.put(pair(2, 2), weak)
    expect(correctionFor(cache, pair(2, 2))).toBeUndefined()
    cache.put(pair(4, 4), matched(1.1, 0.02, 0.03))
    cache.put(pair(6, 6), blank)
    expect(correctionFor(cache, pair(2, 2))).toEqual({
      s: 1.1,
      dx: 0.02,
      dy: 0.03,
    })
    expect(correctionFor(cache, pair(6, 6))).toEqual({
      s: 1.1,
      dx: 0.02,
      dy: 0.03,
    })
    expect(correctionFor(cache, pair(8, 8))).toEqual({
      s: 1.1,
      dx: 0.02,
      dy: 0.03,
    })
  })

  it('gives a landscape page none, even beside a typical correction', () => {
    const cache = fresh()
    cache.put(pair(4, 4), matched(1.1))
    cache.put(pair(2, 2), landscape)
    expect(correctionFor(cache, pair(2, 2))).toBeUndefined()
  })
})
