import { describe, expect, it } from 'vitest'
import { createMatchCache } from '../../src/pageMatch/cache'
import type { Measurement } from '../../src/pageMatch/matcher'
import type { MatchJob, Measurer } from '../../src/pageMatch/measurer'
import {
  flipTarget,
  matchJob,
  pageMatchFor,
  pairsAround,
} from '../../src/pageMatch/plan'

const AA = 'aa'.repeat(32)
const BB = 'bb'.repeat(32)

const state = (authority: string, viewing: string, slot = 0) => ({
  authority,
  slot,
  viewing,
})

describe('flipTarget', () => {
  const editions = ['jp', 'en', 'fr']

  it('gives the previous edition while viewing the authority', () => {
    expect(flipTarget(state('jp', 'jp'), 'en', editions)).toBe('en')
  })

  it('gives the authority while viewing another edition', () => {
    expect(flipTarget(state('jp', 'en'), 'fr', editions)).toBe('jp')
  })

  it('gives the next edition when previous is the edition viewed', () => {
    expect(flipTarget(state('jp', 'jp'), 'jp', editions)).toBe('en')
    expect(flipTarget(state('fr', 'fr'), 'fr', editions)).toBe('jp')
  })

  it('gives nothing for one edition', () => {
    expect(flipTarget(state('jp', 'jp'), 'jp', ['jp'])).toBeUndefined()
  })
})

describe('matchJob', () => {
  it('builds the pair from each page within its file', () => {
    expect(
      matchJob(
        { at: { sha256: AA, nth: 0, page: 3 }, small: 'read-small' },
        { at: { sha256: BB, nth: 1, page: 5 }, small: 'other-small' },
      ),
    ).toEqual({
      pair: { a: { sha256: AA, page: 3 }, b: { sha256: BB, page: 5 } },
      a: 'read-small',
      b: 'other-small',
    })
  })

  it('refuses half a joined spread, a missing place or a missing address', () => {
    const at = { sha256: AA, nth: 0, page: 3 }
    const other = { at: { sha256: BB, nth: 0, page: 3 }, small: 'o' }
    expect(
      matchJob({ at: { ...at, half: 'left' }, small: 'r' }, other),
    ).toBeUndefined()
    expect(
      matchJob(
        { at, small: 'r' },
        { at: { ...other.at, half: 'right' }, small: 'o' },
      ),
    ).toBeUndefined()
    expect(matchJob({ at: undefined, small: 'r' }, other)).toBeUndefined()
    expect(matchJob({ at, small: 'r' }, { at: undefined, small: 'o' })).toBe(
      undefined,
    )
    expect(matchJob({ at, small: undefined }, other)).toBeUndefined()
    expect(matchJob({ at, small: 'r' }, { ...other, small: undefined })).toBe(
      undefined,
    )
  })
})

describe('pairsAround', () => {
  const groups = [0, 1, 2, 3, 4, 5].map((n) => ({ slots: [n] }))
  const make = (slot: number): MatchJob => ({
    pair: { a: { sha256: AA, page: slot }, b: { sha256: BB, page: slot } },
    a: `a${slot}`,
    b: `b${slot}`,
  })
  const pages = (jobs: MatchJob[]) => jobs.map((j) => j.pair.a.page)

  it('measures the place, the two after it and the one before, in that order', () => {
    expect(pages(pairsAround(groups, 2, make))).toEqual([2, 3, 4, 1])
  })

  it('stops at either end', () => {
    expect(pages(pairsAround(groups, 0, make))).toEqual([0, 1, 2])
    expect(pages(pairsAround(groups, 5, make))).toEqual([5, 4])
  })

  it('skips a joined spread', () => {
    const withSpread = [
      { slots: [0] },
      { slots: [1] },
      { slots: [2, 3], spread: true as const },
      { slots: [4] },
    ]
    expect(pages(pairsAround(withSpread, 1, make))).toEqual([1, 4, 0])
  })

  it('skips a place with no counterpart', () => {
    expect(
      pages(
        pairsAround(groups, 2, (slot) => (slot === 3 ? undefined : make(slot))),
      ),
    ).toEqual([2, 4, 1])
  })

  it('gives nothing for a slot in no group', () => {
    expect(pairsAround(groups, 99, make)).toEqual([])
  })

  it("uses a group's first slot", () => {
    const two = [{ slots: [0, 1] }, { slots: [2, 3] }]
    expect(pages(pairsAround(two, 1, make))).toEqual([0, 2])
  })
})

describe('pageMatchFor', () => {
  const job = (page = 1): MatchJob => ({
    pair: { a: { sha256: AA, page }, b: { sha256: BB, page } },
    a: 'a',
    b: 'b',
  })
  const idle: Measurer = { ahead: () => {}, ensure: () => Promise.resolve() }

  it('gives a key per anchor and per pair', () => {
    const cache = createMatchCache(() => undefined)
    const key = (j: MatchJob, anchor: string) =>
      pageMatchFor(j, anchor, cache, idle).key
    expect(key(job(), 'x')).not.toBe(key(job(), 'y'))
    expect(key(job(1), 'x')).not.toBe(key(job(2), 'x'))
    expect(key(job(), 'x')).toBe(key(job(), 'x'))
    const flipped: MatchJob = {
      ...job(),
      pair: { a: job().pair.b, b: job().pair.a },
    }
    expect(key(flipped, 'x')).not.toBe(key(job(), 'x'))
  })

  it('reads the correction when fit is called', () => {
    const cache = createMatchCache(() => undefined)
    const match = pageMatchFor(job(), 'x', cache, idle)
    expect(match.anchor).toBe('x')
    expect(match.fit()).toBeUndefined()
    const m: Measurement = {
      kind: 'matched',
      score: 0.9,
      s: 1.2,
      dx: 0.01,
      dy: 0.02,
      aspectA: 0.7,
      aspectB: 0.7,
    }
    cache.put(job().pair, m)
    expect(match.fit()).toEqual({ s: 1.2, dx: 0.01, dy: 0.02, aspectA: 0.7 })
  })

  it('measured asks the measurer to ensure the job', async () => {
    const asked: MatchJob[] = []
    const measurer: Measurer = {
      ahead: () => {},
      ensure: (j) => {
        asked.push(j)
        return Promise.resolve()
      },
    }
    const j = job()
    await pageMatchFor(
      j,
      'x',
      createMatchCache(() => undefined),
      measurer,
    ).measured?.()
    expect(asked).toEqual([j])
  })
})
