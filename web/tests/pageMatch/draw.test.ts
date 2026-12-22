import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { Decodable } from '../../src/decode'
import {
  artHeight,
  correction,
  frameFor,
  gatedImage,
  naturalFor,
  noteFrame,
  shapeFor,
  WAIT_CAP_MS,
} from '../../src/pageMatch/draw'

const fit = { s: 1.05, dx: 0.01, dy: -0.02 }
const box = { width: 600, height: 1000 }

describe('artHeight', () => {
  it('is the height the art takes in its box when upscaling', () => {
    expect(
      artHeight({ width: 800, height: 1000 }, { w: 700, h: 1000 }, true),
    ).toBeCloseTo(1000, 2)
    expect(artHeight(box, { w: 700, h: 1000 }, true)).toBeCloseTo(857.14, 2)
  })

  it('is no more than the natural height when not upscaling', () => {
    expect(
      artHeight({ width: 800, height: 1000 }, { w: 350, h: 500 }, false),
    ).toBe(500)
  })
})

describe('correction', () => {
  const at = {
    box,
    anchor: { w: 700, h: 1000 },
    drawn: { w: 650, h: 1000 },
    upscale: true,
    hug: 'centre' as const,
  }

  it('correction when flipping', () => {
    const c = correction(fit, at)
    expect(c?.k).toBeCloseTo(0.975, 3)
    expect(c?.x).toBeCloseTo(-8.571, 3)
    expect(c?.y).toBeCloseTo(17.143, 3)
    expect(c?.origin).toBe('50% 50%')
  })

  it('correction in Compare editions', () => {
    const left = correction(fit, { ...at, hug: 'left-edge' })
    expect(left?.x).toBe(0)
    expect(left?.origin).toBe('0% 50%')
    expect(left?.y).toBeCloseTo(17.143, 3)
    const right = correction(fit, { ...at, hug: 'right-edge' })
    expect(right?.x).toBe(0)
    expect(right?.origin).toBe('100% 50%')
  })

  it('uses the natural height when upscaling is off', () => {
    const c = correction(fit, {
      box: { width: 800, height: 1000 },
      anchor: { w: 400, h: 560 },
      drawn: { w: 380, h: 532 },
      upscale: false,
      hug: 'centre',
    })
    expect(c?.k).toBeCloseTo((fit.s * 560) / 532, 6)
  })

  it('draws no correction for a landscape page', () => {
    expect(
      correction(fit, { ...at, drawn: { w: 1400, h: 1000 } }),
    ).toBeUndefined()
    expect(
      correction(fit, { ...at, anchor: { w: 1000, h: 1000 } }),
    ).toBeUndefined()
    expect(
      correction(fit, { ...at, drawn: { w: 1000, h: 1000 } }),
    ).toBeUndefined()
  })

  it('draws no correction without a box or a decoded frame', () => {
    expect(
      correction(fit, { ...at, box: { width: 0, height: 0 } }),
    ).toBeUndefined()
    expect(correction(fit, { ...at, drawn: { w: 0, h: 0 } })).toBeUndefined()
    expect(correction(fit, { ...at, anchor: { w: 0, h: 0 } })).toBeUndefined()
  })
})

describe('the frame registry', () => {
  it('answers the exact address, and the same page at another width by shape', () => {
    noteFrame('/pages/x/1?w=512', { w: 512, h: 700 })
    expect(frameFor('/pages/x/1?w=512')).toEqual({ w: 512, h: 700 })
    expect(frameFor('/pages/x/1?w=1024')).toBeUndefined()
    expect(shapeFor('/pages/x/1?w=1024')).toEqual({ w: 512, h: 700 })
    expect(shapeFor('/pages/x/2?w=512')).toBeUndefined()
  })

  it('keeps a second question mark in the shape', () => {
    noteFrame('/pages/q/1?a=b?c&w=512', { w: 5, h: 7 })
    expect(shapeFor('/pages/q/1?a=b?c&w=900')).toEqual({ w: 5, h: 7 })
    expect(shapeFor('/pages/q/1?a=b&w=900')).toBeUndefined()
  })

  it('answers a larger rendition of a page smaller than the one it was asked at', () => {
    // Smaller than the 1024 asked for, so the server sent the page itself,
    // as it does for any address asking for at least its own size.
    noteFrame('/pages/n/1?w=1024', { w: 340, h: 480 })
    expect(naturalFor('/pages/n/1?w=1024')).toEqual({ w: 340, h: 480 })
    expect(naturalFor('/pages/n/1?w=1536')).toEqual({ w: 340, h: 480 })
    expect(naturalFor('/pages/n/1?w=480')).toEqual({ w: 340, h: 480 })
    expect(naturalFor('/pages/n/1')).toEqual({ w: 340, h: 480 })
    // Asked for less than the page has: resized, to a frame not yet seen.
    expect(naturalFor('/pages/n/1?w=479')).toBeUndefined()
    expect(naturalFor('/pages/n/2?w=1536')).toBeUndefined()
  })

  it('answers no other rendition of a page resized to the one it was asked at', () => {
    noteFrame('/pages/m/1?w=1024', { w: 725, h: 1024 })
    expect(naturalFor('/pages/m/1?w=1536')).toBeUndefined()
    expect(naturalFor('/pages/m/1')).toBeUndefined()
    // A page noted at its own size answers any address that fits it.
    noteFrame('/pages/m/2', { w: 725, h: 1024 })
    expect(naturalFor('/pages/m/2?w=1024')).toEqual({ w: 725, h: 1024 })
    expect(naturalFor('/pages/m/2?w=768')).toBeUndefined()
  })

  it('pushes out the first address when the 65th is noted', () => {
    for (let i = 0; i < 65; i++)
      noteFrame(`/pages/r/${i}?w=512`, { w: 1, h: 2 })
    expect(frameFor('/pages/r/0?w=512')).toBeUndefined()
    expect(frameFor('/pages/r/1?w=512')).toEqual({ w: 1, h: 2 })
    expect(frameFor('/pages/r/64?w=512')).toEqual({ w: 1, h: 2 })
  })
})

describe('gatedImage', () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())

  interface Fake extends Decodable {
    naturalWidth: number
    naturalHeight: number
  }
  const fake = (
    decode: () => Promise<void> = () => Promise.resolve(),
  ): Fake => ({
    src: '',
    naturalWidth: 640,
    naturalHeight: 900,
    decode,
  })

  async function settledBy(p: Promise<void>, ms: number): Promise<boolean> {
    let done = false
    void p.then(() => {
      done = true
    })
    await vi.advanceTimersByTimeAsync(ms)
    return done
  }

  it('notes the size a page decoded to', async () => {
    const image = gatedImage(() => fake())()
    image.src = '/pages/g/1?w=512'
    await image.decode()
    expect(frameFor('/pages/g/1?w=512')).toEqual({ w: 640, h: 900 })
  })

  it('notes the size under the address the reader gave', async () => {
    const resolving = (): Fake => {
      let url = ''
      return {
        naturalWidth: 640,
        naturalHeight: 900,
        decode: () => Promise.resolve(),
        get src() {
          return url
        },
        set src(value: string) {
          url = `http://reader.test${value}`
        },
      }
    }
    const image = gatedImage(resolving)()
    image.src = '/api/works/w/pages/7?w=512'
    await image.decode()
    expect(frameFor('/api/works/w/pages/7?w=512')).toEqual({ w: 640, h: 900 })
  })

  it('holds the present until the measurement', async () => {
    let release: () => void = () => undefined
    const wait = (): Promise<void> => new Promise((r) => (release = r))
    const image = gatedImage(() => fake(), wait)()
    image.src = '/pages/g/2'
    const p = image.decode()
    expect(await settledBy(p, 100)).toBe(false)
    release()
    expect(await settledBy(p, 0)).toBe(true)
  })

  it('stops waiting at the cap', async () => {
    const image = gatedImage(
      () => fake(),
      () => new Promise(() => undefined),
    )()
    image.src = '/pages/g/3'
    const p = image.decode()
    expect(await settledBy(p, WAIT_CAP_MS - 1)).toBe(false)
    expect(await settledBy(p, 1)).toBe(true)
  })

  it('does not wait when not asked', async () => {
    const image = gatedImage(() => fake())()
    image.src = '/pages/g/4'
    expect(await settledBy(image.decode(), 0)).toBe(true)
  })

  it('a failed decode is not held', async () => {
    const wait = vi.fn(() => new Promise(() => undefined))
    const image = gatedImage(
      () => fake(() => Promise.reject(new Error('bad'))),
      wait,
    )()
    await expect(image.decode()).rejects.toThrow('bad')
    expect(wait).not.toHaveBeenCalled()
  })

  it('a failed measurement ends the wait', async () => {
    const image = gatedImage(
      () => fake(),
      () => Promise.reject(new Error('worker')),
    )()
    image.src = '/pages/g/5'
    expect(await settledBy(image.decode(), 0)).toBe(true)
  })
})
