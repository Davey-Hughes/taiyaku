/**
 * Calls `settle` once, when the view in `area` has drawn: every image in it
 * has loaded or failed. A failed page counts, so a broken one does not hold
 * back for good what waits on this. An image counts when it is `complete` as
 * it is checked, or once a `load` or `error` has been heard for the `src` it
 * holds now: one heard for a `src` it has since left counts for nothing,
 * because the page it now asks for is still on its way. Listens on the way
 * down (neither event bubbles); may settle before returning the unsubscribe.
 */
export function whenViewSettled(
  area: HTMLElement,
  settle: () => void,
): () => void {
  const heard = new WeakMap<HTMLImageElement, string>()
  const stop = () => {
    area.removeEventListener('load', hear, true)
    area.removeEventListener('error', hear, true)
  }
  const check = () => {
    for (const image of area.querySelectorAll('img')) {
      if (!image.complete && heard.get(image) !== image.src) return
    }
    stop()
    settle()
  }
  function hear(event: Event) {
    if (event.target instanceof HTMLImageElement) {
      heard.set(event.target, event.target.src)
    }
    check()
  }
  area.addEventListener('load', hear, true)
  area.addEventListener('error', hear, true)
  check()
  return stop
}
