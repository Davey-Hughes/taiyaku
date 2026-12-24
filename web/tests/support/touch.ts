import { cdp } from 'vitest/browser'
import { withoutAct } from './act'
import { middleWhereOver } from './callout'

/**
 * A real finger's tap at a point in the test's frame, outside `act`: Chromium
 * sends its pointer events at the press and its mouse events and click after
 * the lift, each to whatever is topmost there then. The point is carried
 * through the frame's own box, as `mouse` carries it.
 *
 * The press is stamped `at`, in seconds since the epoch, and the lift 20 ms
 * after. Unstamped, the finger was down for as long as this machine took to
 * lift it, which the reader takes for a hold past `TAP_HOLD`. With no `at` the
 * press is now, and so the gap between two taps is this machine's.
 */
export async function tapAt(x: number, y: number, at = Date.now() / 1000) {
  await touchDown(x, y, at)
  await touchUp(at + 0.02)
}

/** The press of `tapAt`, for a case about what happens before the lift. */
export async function touchDown(x: number, y: number, at?: number) {
  const point = inWindow(x, y)
  await withoutAct(async () => {
    await cdp().send('Input.dispatchTouchEvent', {
      type: 'touchStart',
      touchPoints: [point],
      ...(at === undefined ? {} : { timestamp: at }),
    })
    await nextFrame()
  })
}

/** How long after a lift Chromium can still set the hover back, and to spare. */
const TAP_SETTLES = 200
let lifted = -Infinity

/**
 * Waits until the last tap, if one was just made, can no longer move the
 * hover. Chromium keeps what a short tap pressed looking pressed for 150 ms,
 * and then sets the hover to that element, even one gone from the page: a
 * mouse moved in between hovers nothing from then on, until it moves again.
 */
export async function tapSettled() {
  while (performance.now() - lifted < TAP_SETTLES) await nextFrame()
}

/** The lift of `tapAt`. */
export async function touchUp(at?: number) {
  await withoutAct(async () => {
    await cdp().send('Input.dispatchTouchEvent', {
      type: 'touchEnd',
      touchPoints: [],
      ...(at === undefined ? {} : { timestamp: at }),
    })
    lifted = performance.now()
    await nextFrame()
  })
}

/** The finger `touchDown` pressed carried to a point, still down. */
export async function touchMove(x: number, y: number) {
  const point = inWindow(x, y)
  await withoutAct(async () => {
    await cdp().send('Input.dispatchTouchEvent', {
      type: 'touchMove',
      touchPoints: [point],
    })
    await nextFrame()
  })
}

/** The press of `touchDown` taken away by the system, as for a call. */
export async function touchCancel() {
  await withoutAct(async () => {
    await cdp().send('Input.dispatchTouchEvent', {
      type: 'touchCancel',
      touchPoints: [],
    })
    await nextFrame()
  })
}

/**
 * A real finger's swipe, level at `y`, from `from` px past `x` to `to` px
 * past it, outside `act` as `tapAt` is: a touch pressed at the start, moved
 * in steps of 15 px a frame apart, as a hand moves, and lifted at the end.
 * Chromium scrolls whatever the finger lands on, as a phone's would.
 */
export async function swipeAlong(
  x: number,
  y: number,
  from: number,
  to: number,
): Promise<void> {
  await swipeBetween([x + from, y], [x + to, y])
}

/** The swipe of `swipeAlong`, from one point in the test's frame to another. */
export async function swipeBetween(
  [fromX, fromY]: [number, number],
  [toX, toY]: [number, number],
): Promise<void> {
  await withoutAct(async () => {
    await cdp().send('Input.dispatchTouchEvent', {
      type: 'touchStart',
      touchPoints: [inWindow(fromX, fromY)],
    })
    await nextFrame()
    const steps = Math.ceil(
      Math.max(Math.abs(toX - fromX), Math.abs(toY - fromY)) / 15,
    )
    for (let step = 1; step <= steps; step++) {
      await cdp().send('Input.dispatchTouchEvent', {
        type: 'touchMove',
        touchPoints: [
          inWindow(
            fromX + ((toX - fromX) * step) / steps,
            fromY + ((toY - fromY) * step) / steps,
          ),
        ],
      })
      await nextFrame()
    }
    await cdp().send('Input.dispatchTouchEvent', {
      type: 'touchEnd',
      touchPoints: [],
    })
    await nextFrame()
  })
}

/** A place in the test's frame, in the browser window's coordinates. */
function inWindow(x: number, y: number): { x: number; y: number } {
  const frame = window.frameElement
  if (!frame) throw new Error('this file is not running in a frame')
  const box = frame.getBoundingClientRect()
  return {
    x: box.left + (x * box.width) / window.innerWidth,
    y: box.top + (y * box.height) / window.innerHeight,
  }
}

function nextFrame(): Promise<unknown> {
  return new Promise((resolve) => requestAnimationFrame(resolve))
}

/** A real tap at the middle of where `over` lies over `under` (`middleWhereOver`). */
export async function tapWhereOver(over: Element, under: Element) {
  const { x, y } = middleWhereOver(over, under)
  await tapAt(x, y)
}
