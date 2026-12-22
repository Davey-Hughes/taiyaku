import { act } from 'react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { Decodable, ImageFactory } from '../src/decode'
import { type FitPrefs, fitModule } from '../src/modules/fit'
import type { DrawFit } from '../src/pageMatch/cache'
import {
  correction,
  frameFor,
  noteFrame,
  type PageMatch,
  RAPID_MS,
  WAIT_CAP_MS,
} from '../src/pageMatch/draw'
import { PageView } from '../src/PageView'
import type { Frame } from '../src/viewport'
import { mount, rerender } from './support/mount'

/**
 * `PageView` drawing a page lined up with the read page, in `jsdom`: when the
 * correction is chosen, what keeps it, what chooses it again, and the wait for
 * a measurement. `PageView.match.browser.test.tsx` holds the same rules against
 * a real decode and a laid-out box; here the decode is `makeImage`'s fake, as
 * in `PageView.test.tsx`, and the box's size and its `ResizeObserver` are set
 * by the test, since `jsdom` lays nothing out.
 */

/** The read page, noted as a page the reader drew is. */
const ANCHOR = 'read-2.png'
/** Smaller than the box, so Upscale to fit changes the art heights. */
const ANCHOR_FRAME: Frame = { w: 340, h: 480 }
/** What every fake decode decodes to. */
const PAGE_FRAME: Frame = { w: 320, h: 480 }

/** A measured pair: the drawn page enlarged a little and moved up and to the right. */
const FIT: DrawFit = { s: 1.04, dx: 0.012, dy: -0.018 }

const NATURAL: FitPrefs = { ...fitModule.defaults, upscaleToFit: false }

/** The size the wrapper reports; `jsdom` lays nothing out. */
let box = { width: 600, height: 1000 }

/** A page no other test has drawn, so no frame is noted for it. */
let pages = 0
const fresh = () => `page-${++pages}.png`

/** A measurement that never lands. */
const never = () => new Promise<void>(() => {})

function matchOf(
  key: string,
  fit: () => DrawFit | undefined,
  measured: () => Promise<void> = () => Promise.resolve(),
  anchor = ANCHOR,
): PageMatch {
  return { key, anchor, fit, measured }
}

/** A `makeImage` whose decodes land only when the test says, at `PAGE_FRAME`. */
function decoder(): { makeImage: ImageFactory; land: (src: string) => void } {
  const held = new Map<string, () => void>()
  const makeImage: ImageFactory = () => {
    let land!: () => void
    const decoded = new Promise<void>((resolve) => {
      land = resolve
    })
    const image: Decodable & { naturalWidth: number; naturalHeight: number } = {
      src: '',
      naturalWidth: PAGE_FRAME.w,
      naturalHeight: PAGE_FRAME.h,
      decode: () => {
        held.set(image.src, land)
        return decoded
      },
    }
    return image
  }
  const land = (src: string) => {
    const release = held.get(src)
    if (!release) throw new Error(`no decode started for ${src}`)
    release()
  }
  return { makeImage, land }
}

function view(
  src: string,
  makeImage: ImageFactory,
  match?: PageMatch,
  fit: FitPrefs = fitModule.defaults,
) {
  return (
    <PageView
      src={src}
      alt="a page"
      buffered
      makeImage={makeImage}
      match={match}
      fit={fit}
    />
  )
}

const imgIn = (host: HTMLElement) =>
  host.querySelector('img') as HTMLImageElement
const shownIn = (host: HTMLElement) => imgIn(host).getAttribute('src')

/** Mounts `ui` with its wrapper reporting `box` as its size. */
function mountSized(ui: React.ReactNode): HTMLElement {
  const host = mount(ui)
  const wrapper = imgIn(host).parentElement as HTMLElement
  Object.defineProperty(wrapper, 'clientWidth', { get: () => box.width })
  Object.defineProperty(wrapper, 'clientHeight', { get: () => box.height })
  return host
}

/** Runs what a landed decode starts, through to the picture it presents. */
async function flush(): Promise<void> {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0))
  })
}

/** Every `ResizeObserver` `PageView` has made and not disconnected. */
const observers = new Set<FakeResizeObserver>()

class FakeResizeObserver {
  readonly watched = new Set<Element>()
  private readonly told: ResizeObserverCallback
  constructor(told: ResizeObserverCallback) {
    this.told = told
  }
  observe(target: Element): void {
    this.watched.add(target)
    observers.add(this)
  }
  unobserve(target: Element): void {
    this.watched.delete(target)
  }
  disconnect(): void {
    this.watched.clear()
    observers.delete(this)
  }
  /** Answers a resize of `target`, as the browser does once it has laid it out. */
  resized(target: Element): void {
    if (this.watched.has(target))
      this.told([], this as unknown as ResizeObserver)
  }
}

/** The box laid out at `width`, and every observer of it told. */
function resize(host: HTMLElement, width: number): void {
  box = { ...box, width }
  const wrapper = imgIn(host).parentElement as HTMLElement
  act(() => {
    for (const observer of observers) observer.resized(wrapper)
  })
}

/** Read back through `jsdom`'s own style, so the expected string is serialised as the drawn one is. */
const probe = document.createElement('div')

/** The transform `correction` gives a page at `PAGE_FRAME` against `anchor`. */
function transformFor(
  anchor: Frame,
  { upscale = true, width = box.width, fit = FIT } = {},
): string {
  const at = correction(fit, {
    box: { width, height: box.height },
    anchor,
    drawn: PAGE_FRAME,
    upscale,
    hug: 'centre',
  })
  if (at === undefined) throw new Error('no correction for these frames')
  probe.style.transform = `translate(${at.x}px, ${at.y}px) scale(${at.k})`
  return probe.style.transform
}

function expectPlain(img: HTMLImageElement): void {
  expect(img.style.transform).toBe('')
  expect(img.hasAttribute('data-lined-up')).toBe(false)
}

function expectLinedUp(img: HTMLImageElement, transform: string): void {
  expect(img.style.transform).toBe(transform)
  expect(img.hasAttribute('data-lined-up')).toBe(true)
}

beforeEach(() => {
  observers.clear()
  box = { width: 600, height: 1000 }
  noteFrame(ANCHOR, ANCHOR_FRAME)
  vi.stubGlobal('ResizeObserver', FakeResizeObserver)
})

afterEach(() => {
  vi.unstubAllGlobals()
  vi.useRealTimers()
  vi.restoreAllMocks()
})

describe('PageView, lined up with the read page, in jsdom', () => {
  it('wears its correction from the commit that presents its picture', async () => {
    const { makeImage, land } = decoder()
    const a = fresh()
    const b = fresh()
    // B drawn before, as the page a flip shows was on an earlier flip, so its
    // frame is known while it decodes again.
    noteFrame(b, PAGE_FRAME)
    const host = mountSized(view(a, makeImage))
    rerender(
      view(
        b,
        makeImage,
        matchOf('a.b', () => FIT),
      ),
    )
    // The match describes B: A, still on screen, is not drawn by it.
    expect(shownIn(host)).toBe(a)
    expectPlain(imgIn(host))

    land(b)
    await flush()
    expect(shownIn(host)).toBe(b)
    expectLinedUp(imgIn(host), transformFor(ANCHOR_FRAME))
  })

  it('a measurement that lands while the page shows does not move it', async () => {
    const { makeImage, land } = decoder()
    const [a, b, c] = [fresh(), fresh(), fresh()]
    let measured: DrawFit | undefined
    const fit = () => measured
    const host = mountSized(view(a, makeImage))
    rerender(view(b, makeImage, matchOf('a.b', fit)))
    land(b)
    await flush()
    expect(shownIn(host)).toBe(b)
    const img = imgIn(host)
    expectPlain(img)

    // A fresh match of the same key, as every render of the reader hands one.
    measured = FIT
    rerender(view(b, makeImage, matchOf('a.b', fit)))
    expectPlain(img)
    resize(host, 700)
    expectPlain(img)

    // The next picture presented takes the measurement.
    rerender(view(c, makeImage, matchOf('a.c', fit)))
    land(c)
    await flush()
    expect(shownIn(host)).toBe(c)
    expectLinedUp(img, transformFor(ANCHOR_FRAME, { width: 700 }))
  })

  it('waits for its measurement before it is presented', async () => {
    const { makeImage, land } = decoder()
    const [a, b] = [fresh(), fresh()]
    let release!: () => void
    const gate = new Promise<void>((resolve) => {
      release = resolve
    })
    const host = mountSized(view(a, makeImage))
    rerender(
      view(
        b,
        makeImage,
        matchOf(
          'a.b',
          () => FIT,
          () => gate,
        ),
      ),
    )
    land(b)
    await flush()
    // Decoded, and held for the measurement.
    expect(frameFor(b)).toEqual(PAGE_FRAME)
    expect(shownIn(host)).toBe(a)

    release()
    await flush()
    expect(shownIn(host)).toBe(b)
    expectLinedUp(imgIn(host), transformFor(ANCHOR_FRAME))
  })

  it('is presented as it is once the wait reaches its cap', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const advance = (ms: number) =>
      act(async () => {
        await vi.advanceTimersByTimeAsync(ms)
      })
    const { makeImage, land } = decoder()
    const [a, b] = [fresh(), fresh()]
    const host = mountSized(view(a, makeImage))
    rerender(
      view(
        b,
        makeImage,
        matchOf('a.b', () => undefined, never),
      ),
    )
    land(b)
    await advance(WAIT_CAP_MS - 1)
    expect(shownIn(host)).toBe(a)
    await advance(1)
    expect(shownIn(host)).toBe(b)
    expectPlain(imgIn(host))
  })

  it('does not wait while the reader presses on', async () => {
    let now = 1000
    vi.spyOn(performance, 'now').mockImplementation(() => now)
    const { makeImage, land } = decoder()
    const [a, b, c, d] = [fresh(), fresh(), fresh(), fresh()]
    const host = mountSized(view(a, makeImage))
    rerender(view(b, makeImage))
    // Sooner than `RAPID_MS` after the last change: presented once decoded.
    now += RAPID_MS - 1
    rerender(
      view(
        c,
        makeImage,
        matchOf('b.c', () => FIT, never),
      ),
    )
    land(c)
    await flush()
    expect(shownIn(host)).toBe(c)

    // `RAPID_MS` after it, the reader has stopped pressing: it waits again.
    now += RAPID_MS
    rerender(
      view(
        d,
        makeImage,
        matchOf('c.d', () => FIT, never),
      ),
    )
    land(d)
    await flush()
    expect(shownIn(host)).toBe(c)
  })

  it('does not wait for a match with no measurement to wait on', async () => {
    const { makeImage, land } = decoder()
    const [a, b] = [fresh(), fresh()]
    const host = mountSized(view(a, makeImage))
    // As Compare editions hands its companion, which is presented with the
    // read page: a wait would hold that page too.
    rerender(view(b, makeImage, { key: 'a.b', anchor: ANCHOR, fit: () => FIT }))
    land(b)
    await flush()
    expect(shownIn(host)).toBe(b)
    expectLinedUp(imgIn(host), transformFor(ANCHOR_FRAME))
  })

  it('a change of role redraws the page as it now is', async () => {
    const { makeImage, land } = decoder()
    const [a, b] = [fresh(), fresh()]
    const match = matchOf('a.b', () => FIT)
    const host = mountSized(view(a, makeImage))
    rerender(view(b, makeImage, match))
    land(b)
    await flush()
    const img = imgIn(host)
    expectLinedUp(img, transformFor(ANCHOR_FRAME))

    // Page matching turned off: plain in the same commit.
    rerender(view(b, makeImage))
    expectPlain(img)
    rerender(view(b, makeImage, match))
    expectLinedUp(img, transformFor(ANCHOR_FRAME))

    // Another anchor, as after a turn that makes another edition the read one.
    const other = 'read-3.png'
    const otherFrame = { w: 360, h: 480 }
    noteFrame(other, otherFrame)
    const moved = { s: 0.97, dx: -0.01, dy: 0.02 }
    rerender(
      view(
        b,
        makeImage,
        matchOf('b.a', () => moved, undefined, other),
      ),
    )
    expectLinedUp(img, transformFor(otherFrame, { fit: moved }))
  })

  it('keeps a lined-up page lined up when its box resizes', async () => {
    const { makeImage, land } = decoder()
    const [a, b] = [fresh(), fresh()]
    const host = mountSized(view(a, makeImage))
    rerender(
      view(
        b,
        makeImage,
        matchOf('a.b', () => FIT),
      ),
    )
    land(b)
    await flush()
    const img = imgIn(host)
    const narrow = transformFor(ANCHOR_FRAME)
    expectLinedUp(img, narrow)

    resize(host, 900)
    const wide = transformFor(ANCHOR_FRAME, { width: 900 })
    expect(wide).not.toBe(narrow)
    expectLinedUp(img, wide)
  })

  it('watches its box only while a page is lined up in it', async () => {
    const { makeImage, land } = decoder()
    const [a, b] = [fresh(), fresh()]
    const match = matchOf('a.b', () => FIT)
    const host = mountSized(view(a, makeImage))
    const wrapper = imgIn(host).parentElement
    expect(observers.size).toBe(0)

    rerender(view(b, makeImage, match))
    land(b)
    await flush()
    expect([...observers].map((o) => [...o.watched])).toEqual([[wrapper]])

    rerender(view(b, makeImage))
    expect(observers.size).toBe(0)
  })

  it('chooses its correction again when Upscale to fit is turned', async () => {
    const { makeImage, land } = decoder()
    const [a, b] = [fresh(), fresh()]
    const host = mountSized(view(a, makeImage))
    // A read page drawn here, so its natural size is known.
    const known = matchOf('a.b', () => FIT)
    rerender(view(b, makeImage, known))
    land(b)
    await flush()
    const img = imgIn(host)
    const upscaled = transformFor(ANCHOR_FRAME)
    expectLinedUp(img, upscaled)

    // Not upscaled, the pages are drawn at their natural sizes.
    rerender(view(b, makeImage, known, NATURAL))
    const natural = transformFor(ANCHOR_FRAME, { upscale: false })
    expect(natural).not.toBe(upscaled)
    expectLinedUp(img, natural)

    // A read page never drawn here: upscaled, the measurement's shape serves;
    // not upscaled, its natural size counts, and nothing knows it.
    const unseen = 'read-9.png'
    const shape = { w: ANCHOR_FRAME.w / ANCHOR_FRAME.h, h: 1 }
    const byShape = matchOf(
      'a9.b',
      () => ({ ...FIT, aspectA: shape.w }),
      undefined,
      unseen,
    )
    rerender(view(b, makeImage, byShape))
    expectLinedUp(img, transformFor(shape))
    rerender(view(b, makeImage, byShape, NATURAL))
    expectPlain(img)
    rerender(view(b, makeImage, byShape))
    expectLinedUp(img, transformFor(shape))
  })

  it('stays lined up, not upscaled, when the page and the read page move to a larger rendition', async () => {
    const { makeImage, land } = decoder()
    // Both smaller than the renditions asked for, so each is the page itself.
    const read = (w: number) => `read-7.png?w=${w}`
    const page = fresh()
    const at = (w: number) => `${page}?w=${w}`
    const match = (w: number) =>
      matchOf(`a.b|${w}`, () => FIT, undefined, read(w))
    noteFrame(read(1024), ANCHOR_FRAME)
    const host = mountSized(view(fresh(), makeImage, undefined, NATURAL))
    rerender(view(at(1024), makeImage, match(1024), NATURAL))
    land(at(1024))
    await flush()
    const natural = transformFor(ANCHOR_FRAME, { upscale: false })
    expectLinedUp(imgIn(host), natural)

    // A zoom step or a resize across a rung, flipped: the read page is not on
    // screen, so it is never decoded at the new size.
    rerender(view(at(1536), makeImage, match(1536), NATURAL))
    land(at(1536))
    await flush()
    expect(shownIn(host)).toBe(at(1536))
    expectLinedUp(imgIn(host), natural)
  })

  it('draws a page plain when Upscale to fit is turned as the next decodes', async () => {
    const { makeImage, land } = decoder()
    const [a, b, c] = [fresh(), fresh(), fresh()]
    const unseen = 'read-9.png'
    const byShape = (key: string) =>
      matchOf(
        key,
        () => ({ ...FIT, aspectA: ANCHOR_FRAME.w / ANCHOR_FRAME.h }),
        undefined,
        unseen,
      )
    const host = mountSized(view(a, makeImage))
    rerender(view(b, makeImage, byShape('a.b')))
    land(b)
    await flush()
    const img = imgIn(host)
    expect(img.hasAttribute('data-lined-up')).toBe(true)

    // B stays on screen while C decodes, and is drawn plain under the new
    // setting rather than by a frame of the wrong kind.
    const next = byShape('a.c')
    rerender(view(c, makeImage, next))
    rerender(view(c, makeImage, next, NATURAL))
    expect(shownIn(host)).toBe(b)
    expectPlain(img)

    // C was asked for upscaled, and lands chosen for how it is drawn.
    land(c)
    await flush()
    expect(shownIn(host)).toBe(c)
    expectPlain(img)
  })

  it('a page first drawn the plain way stays plain when it loads, and is noted', async () => {
    const { makeImage } = decoder()
    const p = fresh()
    const host = mountSized(
      view(
        p,
        makeImage,
        matchOf('a.p', () => FIT),
      ),
    )
    const img = imgIn(host)
    expectPlain(img)

    Object.defineProperty(img, 'naturalWidth', { value: PAGE_FRAME.w })
    Object.defineProperty(img, 'naturalHeight', { value: PAGE_FRAME.h })
    act(() => {
      img.dispatchEvent(new Event('load'))
    })
    // Under the address the reader gave, which is how it asks for an anchor.
    expect(frameFor(p)).toEqual(PAGE_FRAME)
    expect(frameFor(img.src)).toBeUndefined()
    expectPlain(img)
    // Not for want of a correction: one exists now its frame is known.
    expect(transformFor(ANCHOR_FRAME)).not.toBe('')
  })
})
