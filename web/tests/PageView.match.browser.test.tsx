import { act } from 'react'
import { beforeEach, describe, expect, it } from 'vitest'
import type { ImageFactory } from '../src/decode'
import { type FitPrefs, fitModule } from '../src/modules/fit'
import type { DrawFit } from '../src/pageMatch/cache'
import {
  correction,
  frameFor,
  noteFrame,
  type PageMatch,
} from '../src/pageMatch/draw'
import { PageView } from '../src/PageView'
import type { Frame } from '../src/viewport'
import { withoutAct } from './support/act'
import { beforeUnmount, mount, rerender, unmount } from './support/mount'
import { scenePng } from './support/servedScenes'

/**
 * `PageView` drawing a page lined up with the read page: the transform it
 * wears, when that is chosen, and what may change it. In a browser, because
 * the correction is worked out from the box's laid-out size and from the
 * frames a real decode, or a real `load`, notes.
 */

/** The read page: an address with a frame noted for it, as a page the reader drew has. */
const ANCHOR = '/api/works/w/raw/pages/2'
const ANCHOR_FRAME: Frame = { w: 680, h: 960 }

/** A measured pair: the drawn page enlarged a little and moved up and to the right. */
const FIT: DrawFit = { s: 1.04, dx: 0.012, dy: -0.018 }

const BOX = { width: 600, height: 1000 }

/**
 * A page no other test has drawn, so no frame is noted for it yet: each is one
 * pixel wider than the last.
 */
let nextWidth = 160
async function freshPage(): Promise<string> {
  const width = nextWidth++
  const png = await scenePng({
    width,
    height: 240,
    scene: 'panels',
    art: [10, 16, 205],
  })
  return `data:image/png;base64,${png}`
}

function matchOf(
  key: string,
  fit: () => DrawFit | undefined,
  measured: () => Promise<void> = () => Promise.resolve(),
  anchor = ANCHOR,
): PageMatch {
  return { key, anchor, fit, measured }
}

function view(
  src: string,
  match?: PageMatch,
  width = BOX.width,
  makeImage?: ImageFactory,
  fit: FitPrefs = fitModule.defaults,
) {
  return (
    <div
      className="box"
      style={{ width: `${width}px`, height: `${BOX.height}px` }}
    >
      <PageView
        src={src}
        alt="a page"
        buffered={true}
        fit={fit}
        match={match}
        makeImage={makeImage}
      />
    </div>
  )
}

const imgIn = (host: HTMLElement) =>
  host.querySelector('img') as HTMLImageElement
const shownIn = (host: HTMLElement) => imgIn(host).getAttribute('src')

/** Waits until `check` holds, or gives up: a decode is real here, so nothing is synchronous. */
async function until(check: () => boolean, ms = 2000): Promise<void> {
  const deadline = performance.now() + ms
  while (performance.now() < deadline) {
    if (check()) return
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 10))
    })
  }
  if (check()) return
  throw new Error('condition never held')
}

async function pause(ms: number): Promise<void> {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, ms))
  })
}

/** Two frames: long enough for a `ResizeObserver` to have answered a resize. */
async function frames(): Promise<void> {
  await act(async () => {
    await new Promise<void>((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
    )
  })
}

/** A measurement that never lands. */
const never = () => new Promise<void>(() => {})

/** A `makeImage` whose decodes finish only once the test releases them. */
function holding(): { makeImage: ImageFactory; release: () => void } {
  let release!: () => void
  const held = new Promise<void>((resolve) => {
    release = resolve
  })
  const makeImage: ImageFactory = () => {
    const image = new Image()
    const decode = image.decode.bind(image)
    image.decode = () => held.then(decode)
    return image
  }
  return { makeImage, release }
}

/** Read back through the browser, so the expected string is serialised as the drawn one is. */
const probe = document.createElement('div')

/** The transform `correction` gives `picture` against `anchor` in a box of `box`. */
function transformFor(
  picture: string,
  anchor: Frame,
  box: { width: number; height: number } = BOX,
  upscale = fitModule.defaults.upscaleToFit,
): string {
  const drawn = frameFor(picture)
  if (drawn === undefined) throw new Error('no frame noted for the picture')
  const at = correction(FIT, {
    box,
    anchor,
    drawn,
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

beforeEach(() => {
  noteFrame(ANCHOR, ANCHOR_FRAME)
})

describe('PageView, lined up with the read page', () => {
  it('wears its correction from the frame its picture appears', async () => {
    const a = await freshPage()
    const b = await freshPage()
    // B drawn before, as the page a flip shows was on an earlier flip, so its
    // frame is known before it decodes again.
    const host = mount(view(b))
    await until(() => frameFor(b) !== undefined)
    rerender(view(a))
    await until(() => shownIn(host) === a)

    const img = imgIn(host)
    const atChange: string[] = []
    const watch = new MutationObserver(() => {
      if (img.getAttribute('src') === b) atChange.push(img.style.transform)
    })
    watch.observe(img, { attributeFilter: ['src'] })
    beforeUnmount(() => watch.disconnect())

    const { makeImage, release } = holding()
    const match = matchOf('a.b', () => FIT)
    rerender(view(b, match, BOX.width, makeImage))
    await pause(100)
    expect(shownIn(host)).toBe(a)
    expectPlain(img)

    // Outside `act`, which runs passive effects in the pass that commits: here
    // the browser's own scheduler runs them, after the observer has looked.
    await withoutAct(async () => {
      release()
      const deadline = performance.now() + 2000
      while (shownIn(host) !== b && performance.now() < deadline)
        await new Promise((resolve) => setTimeout(resolve, 10))
    })
    await frames()
    expect(atChange).toEqual([transformFor(b, ANCHOR_FRAME)])
    expect(img.hasAttribute('data-lined-up')).toBe(true)
  })

  it('a measurement that lands while the page shows does not move it', async () => {
    const a = await freshPage()
    const b = await freshPage()
    const c = await freshPage()
    let measured: DrawFit | undefined
    const fit = () => measured

    const host = mount(view(a))
    await until(() => shownIn(host) === a)
    rerender(view(b, matchOf('a.b', fit)))
    await until(() => shownIn(host) === b)
    const img = imgIn(host)
    expectPlain(img)

    measured = FIT
    rerender(view(b, matchOf('a.b', fit)))
    expectPlain(img)

    const box = host.querySelector('.box') as HTMLElement
    box.style.width = '700px'
    await frames()
    expectPlain(img)

    rerender(view(c, matchOf('a.c', fit), 700))
    await until(() => shownIn(host) === c)
    expect(img.style.transform).toBe(
      transformFor(c, ANCHOR_FRAME, { width: 700, height: BOX.height }),
    )
    expect(img.hasAttribute('data-lined-up')).toBe(true)
  })

  it('waits for the measurement up to the cap', async () => {
    const a = await freshPage()
    const b = await freshPage()
    let release!: () => void
    const gate = new Promise<void>((resolve) => {
      release = resolve
    })
    let decoded = false
    const timed: ImageFactory = () => {
      const image = new Image()
      const decode = image.decode.bind(image)
      image.decode = () =>
        decode().then(() => {
          decoded = true
        })
      return image
    }

    const host = mount(view(a))
    await until(() => shownIn(host) === a)
    const waiting = matchOf(
      'a.b',
      () => FIT,
      () => gate,
    )
    rerender(view(b, waiting, BOX.width, timed))
    await until(() => decoded)
    await pause(200)
    expect(shownIn(host)).toBe(a)
    release()
    await until(() => shownIn(host) === b)
    expect(imgIn(host).style.transform).toBe(transformFor(b, ANCHOR_FRAME))
    expect(imgIn(host).hasAttribute('data-lined-up')).toBe(true)

    // Never measured: drawn as it is once the cap runs out.
    unmount(host)
    const again = mount(view(a))
    await until(() => shownIn(again) === a)
    const late = imgIn(again)
    // Timed at the change itself, not when a poll next looks.
    let from = 0
    let elapsed: number | undefined
    const watch = new MutationObserver(() => {
      if (elapsed === undefined && late.getAttribute('src') === b)
        elapsed = performance.now() - from
    })
    watch.observe(late, { attributeFilter: ['src'] })
    beforeUnmount(() => watch.disconnect())
    const unmeasured = matchOf('a.b', () => undefined, never)
    from = performance.now()
    rerender(view(b, unmeasured))
    // Presented at all, with a measurement that never lands, it was let go by
    // the cap; `PageView.match.test.tsx` pins the cap exactly on a mocked clock.
    await until(() => elapsed !== undefined, Number.POSITIVE_INFINITY)
    expect(elapsed).toBeGreaterThanOrEqual(450)
    expectPlain(late)
  })

  it('does not wait during rapid presses', async () => {
    const a = await freshPage()
    const b = await freshPage()
    const c = await freshPage()
    const host = mount(view(a))
    await until(() => shownIn(host) === a)

    // Asked for at once after the last change, well inside `RAPID_MS`. A page
    // that waited would ask for its measurement, so one never asked for proves
    // no wait, with no clock to read.
    let asked = 0
    const unmeasured = matchOf(
      'b.c',
      () => FIT,
      () => {
        asked += 1
        return never()
      },
    )
    rerender(view(b))
    rerender(view(c, unmeasured))
    await until(() => shownIn(host) === c, Number.POSITIVE_INFINITY)
    expect(asked).toBe(0)
  })

  it('a change of role redraws the page as it now is', async () => {
    const a = await freshPage()
    const b = await freshPage()
    const match = matchOf('a.b', () => FIT)
    const host = mount(view(a))
    await until(() => shownIn(host) === a)
    rerender(view(b, match))
    await until(() => imgIn(host).hasAttribute('data-lined-up'))
    const img = imgIn(host)

    rerender(view(b))
    expectPlain(img)

    rerender(view(b, match))
    expect(img.style.transform).toBe(transformFor(b, ANCHOR_FRAME))
    expect(img.hasAttribute('data-lined-up')).toBe(true)
  })

  it('keeps a lined-up page lined up when its box resizes', async () => {
    const a = await freshPage()
    const b = await freshPage()
    // An anchor never drawn here: its shape comes from the measurement.
    const unseen = '/api/works/w/raw/pages/9'
    const shape = { w: ANCHOR_FRAME.w / ANCHOR_FRAME.h, h: 1 }
    const measured = { ...FIT, aspectA: shape.w }
    const host = mount(view(a))
    await until(() => shownIn(host) === a)
    rerender(
      view(
        b,
        matchOf('a.b', () => measured, undefined, unseen),
      ),
    )
    await until(() => imgIn(host).hasAttribute('data-lined-up'))
    const img = imgIn(host)
    const narrow = transformFor(b, shape)
    expect(img.style.transform).toBe(narrow)

    const box = host.querySelector('.box') as HTMLElement
    box.style.width = '900px'
    await frames()
    const wide = transformFor(b, shape, { width: 900, height: BOX.height })
    expect(wide).not.toBe(narrow)
    expect(img.style.transform).toBe(wide)
    expect(img.hasAttribute('data-lined-up')).toBe(true)
  })

  it('chooses its correction again when Upscale to fit is turned', async () => {
    const a = await freshPage()
    const b = await freshPage()
    const natural = { ...fitModule.defaults, upscaleToFit: false }
    // An anchor never drawn here: upscaled, its shape comes from the
    // measurement; not upscaled, its natural size counts, and nothing knows it.
    const unseen = '/api/works/w/raw/pages/9'
    const shape = { w: ANCHOR_FRAME.w / ANCHOR_FRAME.h, h: 1 }
    const byShape = matchOf(
      'a.b',
      () => ({ ...FIT, aspectA: shape.w }),
      undefined,
      unseen,
    )
    const host = mount(view(a))
    await until(() => shownIn(host) === a)
    rerender(view(b, byShape))
    await until(() => imgIn(host).hasAttribute('data-lined-up'))
    const img = imgIn(host)
    expect(img.style.transform).toBe(transformFor(b, shape))

    rerender(view(b, byShape, BOX.width, undefined, natural))
    expectPlain(img)
    rerender(view(b, byShape))
    expect(img.style.transform).toBe(transformFor(b, shape))

    // An anchor drawn before: its natural size is known, so the page stays
    // lined up, at its own size.
    const known = matchOf('a2.b', () => FIT)
    rerender(view(b, known))
    rerender(view(b, known, BOX.width, undefined, natural))
    expect(img.style.transform).toBe(transformFor(b, ANCHOR_FRAME, BOX, false))
    expect(img.hasAttribute('data-lined-up')).toBe(true)
  })

  it('draws a page plain when Upscale to fit is turned as the next decodes', async () => {
    const a = await freshPage()
    const b = await freshPage()
    const c = await freshPage()
    const natural = { ...fitModule.defaults, upscaleToFit: false }
    const unseen = '/api/works/w/raw/pages/9'
    const shape = { w: ANCHOR_FRAME.w / ANCHOR_FRAME.h, h: 1 }
    const byShape = (key: string) =>
      matchOf(key, () => ({ ...FIT, aspectA: shape.w }), undefined, unseen)
    const host = mount(view(a))
    await until(() => shownIn(host) === a)
    rerender(view(b, byShape('a.b')))
    await until(() => imgIn(host).hasAttribute('data-lined-up'))
    const img = imgIn(host)

    // B stays on screen while C is held, and is drawn plain under the new
    // setting rather than by a frame of the wrong kind.
    const { makeImage, release } = holding()
    const next = byShape('a.c')
    rerender(view(c, next, BOX.width, makeImage))
    rerender(view(c, next, BOX.width, makeImage, natural))
    expect(shownIn(host)).toBe(b)
    expectPlain(img)

    // C was asked for upscaled, and lands chosen for how it is drawn.
    release()
    await until(() => shownIn(host) === c)
    expectPlain(img)
  })

  it('a page first drawn the plain way stays plain when it loads', async () => {
    const p = await freshPage()
    const match = matchOf('a.p', () => FIT)
    const host = mount(view(p, match))
    const img = imgIn(host)
    expectPlain(img)

    await until(() => frameFor(p) !== undefined)
    await frames()
    expectPlain(img)
    // Not for want of a correction: one exists now its frame is known.
    expect(transformFor(p, ANCHOR_FRAME)).not.toBe('')
  })
})
