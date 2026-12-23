// Shared by the browser tests that drive the page with the real mouse
// outside `act`, as the app meets its inputs.
import { withoutAct } from './act'
import { mouse } from './mouse'
import { tapSettled } from './touch'

export { withoutAct }

/**
 * Real inputs, and the page's answer to them, as the app meets them:
 * outside `act`, which would draw what each update set only as it ended,
 * and with React told so, which otherwise warns of every update outside it.
 * Two frames let the last update's effects run before `act` is the rule
 * again.
 */
export async function byHand<T>(run: () => T | Promise<T>): Promise<T> {
  return withoutAct(async () => {
    const value = await run()
    for (let frame = 0; frame < 2; frame++) {
      await new Promise((resolve) => requestAnimationFrame(resolve))
    }
    return value
  })
}

/**
 * Waits until `holds`, outside `act` (`byHand`), where `settleUntil`'s
 * own `act` would be warned of; throws naming `what` after 2 s.
 */
export async function until(what: string, holds: () => boolean) {
  const end = performance.now() + 2000
  while (!holds()) {
    if (performance.now() > end) {
      throw new Error(`${what}: not drawn within 2000 ms`)
    }
    await new Promise((resolve) => setTimeout(resolve, 20))
  }
}

/** The real mouse to the middle of `el`, once a tap just made has settled. */
export async function pointAt(el: Element) {
  await tapSettled()
  const box = el.getBoundingClientRect()
  await mouse.moveTo(box.left + box.width / 2, box.top + box.height / 2)
}

/** A real press and release of the mouse's button at the middle of `el`. */
export async function clickAt(el: Element) {
  await pointAt(el)
  await mouse.press()
  await mouse.release()
}
