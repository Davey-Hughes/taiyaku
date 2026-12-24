import { onTestFinished } from 'vitest'
import { cdp, userEvent } from 'vitest/browser'
import { PHONE_LAYOUT } from '../../src/phoneLayout'
import { RESEAT_MS } from '../../src/reseatTiming'
import { beforeUnmount } from './mount'

/** Lets `count` frames be drawn. */
export async function frames(count: number): Promise<void> {
  for (let i = 0; i < count; i += 1) {
    await new Promise(requestAnimationFrame)
  }
}

/** Frames until the document's scroll has held for three of them, as a wheel's scroll ends. */
export async function stillPage(): Promise<void> {
  let held = 0
  let was = scrollY
  while (held < 3) {
    await new Promise(requestAnimationFrame)
    held = scrollY === was ? held + 1 : 0
    was = scrollY
  }
}

/**
 * Keeps the page's scroll from ending for the rest of the case, as a
 * flick's glide keeps it going on a phone. Chromium ends a wheel's scroll
 * in the frame it moved, and the phone bar rests in the page there at the
 * same pixels (`phoneBar.ts`), so without this the bar's track itself would
 * never be what a case reads.
 */
export function scrollNeverEnds(): void {
  const held = (event: Event) => event.stopImmediatePropagation()
  addEventListener('scrollend', held, { capture: true })
  onTestFinished(() => {
    removeEventListener('scrollend', held, { capture: true })
  })
}

/**
 * Lets any motion `ms` long started by now end, a reseat unless told, and the
 * frames after its last one be drawn: a case about where a list comes to
 * rest reads it here, not while it is still moving.
 */
export async function afterMotion(ms: number = RESEAT_MS): Promise<void> {
  await new Promise((done) => setTimeout(done, ms))
  await frames(2)
}

/** `count` sizes evenly from `from` to `to`, rounded, `from` left out. */
export const ramp = (from: number, to: number, count: number) =>
  Array.from({ length: count }, (_, i) =>
    Math.round(from + ((to - from) * (i + 1)) / count),
  )

/**
 * Sizes the test's frame, not the browser window; a side left out keeps its
 * size. The frame's box reads `--viewport-width` and `--viewport-height`
 * from the page around it, and `page.viewport` writes them there each time
 * it is called, even at the size it set last, when it sends nothing to the
 * browser. So a size written there gives way to the next `page.viewport`.
 * A size on the frame's own style, or these properties set on the frame
 * itself, would override them and outlast it.
 */
export function sizeFrame(size: { width?: number; height?: number }): void {
  if (window.parent === window) {
    throw new Error('this file is not running in a frame')
  }
  const sizes = window.parent.document.body.style
  if (size.width !== undefined) {
    sizes.setProperty('--viewport-width', `${size.width}px`)
  }
  if (size.height !== undefined) {
    sizes.setProperty('--viewport-height', `${size.height}px`)
  }
}

/**
 * Drags the test's frame through `sizes` as a drag's sizes arrive: each
 * sizes it (`sizeFrame`) from the page around it, in a task between two
 * frames, so each frame lays a new size unless the next is due before the
 * task runs (`sizedInFrames`), and a step that leaves out a side keeps it.
 * Not `page.viewport`: at a new size it goes to Playwright, which resizes the
 * browser's window as well as the frame and answers when that is done, not a
 * frame at a time, so it cannot pace one size a frame. Gives the size each
 * frame was drawn at, from the first to the one that drew the last.
 */
export async function dragged(
  sizes: readonly { width?: number; height?: number }[],
): Promise<{ width: number; height: number }[]> {
  const outer = window.parent
  const seen: { width: number; height: number }[] = []
  let done = false
  const watch = () => {
    if (done) return
    seen.push({ width: window.innerWidth, height: window.innerHeight })
    requestAnimationFrame(watch)
  }
  requestAnimationFrame(watch)
  await new Promise<void>((resolve) => {
    let i = 0
    const step = () => {
      if (i === sizes.length) return resolve()
      const size = sizes[i]
      i += 1
      outer.setTimeout(() => {
        sizeFrame(size)
        requestAnimationFrame(step)
      }, 0)
    }
    requestAnimationFrame(step)
  })
  done = true
  return seen
}

/**
 * Gives each frame the next of `sizes`, for a case that needs a change in the
 * very next frame. `dragged` sets a size in a task between two frames, which
 * can lose to the second where the first's work outlasts it, as at 120 frames
 * a second: a size is then drawn twice. Here it is set in the frame, by the
 * page around it, whose animation frame runs before any of the test's. Every
 * `resize` is then heard a frame after its size is laid. In `dragged` only the
 * first is, and from the second on it is heard before the size is laid, so
 * `dragged` is for every other case. Gives what `dragged` gives.
 */
export async function sizedInFrames(
  sizes: readonly { width?: number; height?: number }[],
): Promise<{ width: number; height: number }[]> {
  const outer = window.parent
  const seen: { width: number; height: number }[] = []
  await new Promise<void>((resolve) => {
    let sent = 0
    const step = () => {
      sizeFrame(sizes[sent])
      sent += 1
      if (sent < sizes.length) outer.requestAnimationFrame(step)
    }
    const watch = () => {
      seen.push({ width: window.innerWidth, height: window.innerHeight })
      if (sent === sizes.length) return resolve()
      if (seen.length === 1) outer.requestAnimationFrame(step)
      requestAnimationFrame(watch)
    }
    requestAnimationFrame(watch)
  })
  return seen
}

/**
 * Runs `read` in each frame from here until `stop` is called or the test's
 * page is unmounted (`beforeUnmount`), as drawn: in an observer made after
 * the page's, so after its lists and its Continue row are laid, of a box
 * resized each frame, so that it runs in every frame and not only those the
 * page resizes in.
 */
export function eachFrame(read: () => void): () => void {
  const ticker = document.createElement('div')
  ticker.style.cssText =
    'position: fixed; left: 0; top: 0; width: 1px; height: 1px; visibility: hidden; pointer-events: none'
  document.body.append(ticker)
  const observer = new ResizeObserver(read)
  observer.observe(ticker)
  let on = true
  let rafId = 0
  const tick = () => {
    if (!on) return
    ticker.style.width = ticker.style.width === '1px' ? '2px' : '1px'
    rafId = requestAnimationFrame(tick)
  }
  rafId = requestAnimationFrame(tick)
  const stop = () => {
    if (!on) return
    on = false
    cancelAnimationFrame(rafId)
    observer.disconnect()
    ticker.remove()
  }
  beforeUnmount(stop)
  return stop
}

/** Whether `animation` is a script's Web Animation, not a CSS one. */
export const scripted = (animation: Animation) =>
  !(animation instanceof CSSTransition || animation instanceof CSSAnimation)

/**
 * How many Web Animations run anywhere in `tile`, whichever element they
 * move: a glide is one, and a corner control's CSS fade, which a pointer
 * over the tile starts, is not.
 */
export const scriptedIn = (tile: Element) =>
  tile.getAnimations({ subtree: true }).filter(scripted).length

/** `screen.orientation`'s types as the DevTools session spells them. */
const SESSION_ORIENTATION = {
  'portrait-primary': 'portraitPrimary',
  'portrait-secondary': 'portraitSecondary',
  'landscape-primary': 'landscapePrimary',
  'landscape-secondary': 'landscapeSecondary',
} as const

/**
 * Turns the screen the page reports (`screen.orientation`) over the DevTools
 * session and puts it back when the test ends, for the reason
 * `Cover.browser.test.tsx`'s `atDensity` gives. The frame's view and
 * `(orientation: …)` follow its box instead. Call it once the page has its
 * size, which a turn sends unless given a `size`: a `page.viewport` to a new
 * size sends the browser's own metrics over a turn. Give a turn that sizes
 * the frame past the page's edge that `size`, as a phone's window turns with
 * its screen: the unscaled frame takes no pointer past the page's edge.
 */
export async function screenTurns() {
  const { cssLayoutViewport } = await cdp().send('Page.getLayoutMetrics')
  const read = {
    width: cssLayoutViewport.clientWidth,
    height: cssLayoutViewport.clientHeight,
  }
  const as = (type: OrientationType, angle: number, size = read) =>
    cdp().send('Emulation.setDeviceMetricsOverride', {
      width: size.width,
      height: size.height,
      screenWidth: screen.width,
      screenHeight: screen.height,
      deviceScaleFactor: devicePixelRatio,
      mobile: false,
      screenOrientation: { type: SESSION_ORIENTATION[type], angle },
    })
  const { type, angle } = screen.orientation
  onTestFinished(async () => {
    await as(type, angle)
  })
  return (
    to: 'portrait-primary' | 'landscape-primary',
    size?: { width: number; height: number },
  ) => as(to, to === 'portrait-primary' ? 0 : 90, size)
}

/**
 * Asks for reduced motion where `on`, and for no preference where not: an
 * empty value would ask the system, which can be set to reduce motion.
 */
export const reducedMotion = (on: boolean) =>
  cdp().send('Emulation.setEmulatedMedia', {
    features: [
      {
        name: 'prefers-reduced-motion',
        value: on ? 'reduce' : 'no-preference',
      },
    ],
  })

function mainOf(host: HTMLElement): HTMLElement {
  const main = host.querySelector('main')
  if (main === null) throw new Error('no main')
  return main
}

/** The element that scrolls: `<main>` beside the sidebar, the document in the phone layout. */
export const scrollerOf = (host: HTMLElement): Element =>
  matchMedia(PHONE_LAYOUT).matches
    ? (document.scrollingElement ?? document.documentElement)
    : mainOf(host)

/** Turns the mouse's wheel over the page until `y` px down, and waits for it to rest. */
export async function wheeledTo(host: HTMLElement, y: number) {
  const scroller = scrollerOf(host)
  for (let turn = 0; scroller.scrollTop < y - 1 && turn < 20; turn++) {
    await userEvent.wheel(mainOf(host), {
      delta: { y: Math.ceil(y - scroller.scrollTop) },
    })
    let still = 0
    let was = scroller.scrollTop
    while (still < 3) {
      await frames(1)
      still = scroller.scrollTop === was ? still + 1 : 0
      was = scroller.scrollTop
    }
  }
}
