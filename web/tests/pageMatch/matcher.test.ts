import { describe, expect, it } from 'vitest'
import {
  type Gray,
  invert,
  matchPages,
  type Measurement,
  measurePair,
  resize,
  toGray,
} from '../../src/pageMatch/matcher'
import { loadContract } from '../support/contracts'
import { type Scene, type ScenePage, sceneGray } from '../support/pageScenes'

interface Contract {
  scenes: Record<string, Scene>
  cases: Array<{ name: string; a: ScenePage; b: ScenePage }>
}

const contract = loadContract<Contract>('page-match')

function pair(name: string): [Gray, Gray] {
  const c = contract.cases.find((x) => x.name === name)
  if (!c) throw new Error(name)
  return [sceneGray(c.a, contract.scenes), sceneGray(c.b, contract.scenes)]
}

function flat(width: number, height: number, value: number): Gray {
  return { width, height, data: new Float32Array(width * height).fill(value) }
}

describe('resize', () => {
  it('to the same size returns the page itself', () => {
    const g = flat(340, 480, 10)
    expect(resize(g, g.width, g.height)).toBe(g)
  })

  it('keeps a flat page flat', () => {
    const g = flat(340, 480, 128)
    for (const [w, h] of [
      [85, 120],
      [400, 565],
    ]) {
      const out = resize(g, w, h)
      expect(out.width).toBe(w)
      expect(out.height).toBe(h)
      for (const v of out.data) expect(Math.abs(v - 128)).toBeLessThan(1e-3)
    }
  })
})

describe('toGray', () => {
  it('weighs red, green and blue as 0.299, 0.587 and 0.114', () => {
    const got = toGray([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255], 3, 1)
    const want = [76.245, 149.685, 29.07]
    want.forEach((w, i) => {
      expect(got.data[i]).toBeCloseTo(w, 4)
    })
  })
})

// Each case is a full search, so a loaded runner can take seconds.
describe('matchPages', { timeout: 30_000 }, () => {
  it('finds the placement the prototype found', () => {
    const [a, b] = pair('b printed smaller and lower')
    const got = matchPages(a, b)
    expect(got.score).toBeCloseTo(0.9528, 4)
    expect(got.s).toBeCloseTo(1.055, 4)
    expect(got.dx).toBeCloseTo(0.5 / 480, 6)
    expect(got.dy).toBeCloseTo(10 / 480, 6)
  })

  it("scores nothing when A's middle is flat", () => {
    const [a, b] = pair('art only outside the middle')
    expect(matchPages(a, b)).toEqual({ score: -1, s: 1, dx: 0, dy: 0 })
  })
})

describe('measurePair', { timeout: 30_000 }, () => {
  it('reads a page with no pixels as blank, with no shape', () => {
    const [page] = pair('the same page')
    const none = (width: number, height: number): Gray => ({
      width,
      height,
      data: new Float32Array(0),
    })
    expect(measurePair(page, none(340, 0))).toEqual({
      kind: 'blank',
      aspectA: page.width / page.height,
      aspectB: 0,
    })
    expect(measurePair(none(0, 0), page)).toEqual({
      kind: 'blank',
      aspectA: 0,
      aspectB: page.width / page.height,
    })
  })
})

describe('invert', () => {
  const m: Measurement = {
    kind: 'matched',
    score: 0.9,
    s: 1.25,
    dx: 0.02,
    dy: -0.01,
    aspectA: 0.7,
    aspectB: 0.68,
  }

  it('undoes a measurement', () => {
    const got = invert(m)
    if (got.kind !== 'matched') throw new Error('kind')
    expect(got.s).toBeCloseTo(0.8, 12)
    expect(got.dx).toBeCloseTo(-0.016, 12)
    expect(got.dy).toBeCloseTo(0.008, 12)
    expect(got.aspectA).toBe(0.68)
    expect(got.aspectB).toBe(0.7)
    const back = invert(got)
    if (back.kind !== 'matched') throw new Error('kind')
    expect(back.s).toBeCloseTo(m.s, 12)
    expect(back.dx).toBeCloseTo(m.dx, 12)
    expect(back.dy).toBeCloseTo(m.dy, 12)
  })

  it("keeps a weak one's score and swaps its aspects", () => {
    const weak: Measurement = {
      kind: 'weak',
      score: 0.3,
      aspectA: 0.7,
      aspectB: 0.68,
    }
    expect(invert(weak)).toEqual({
      kind: 'weak',
      score: 0.3,
      aspectA: 0.68,
      aspectB: 0.7,
    })
  })
})
