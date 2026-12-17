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
      // `complete` is also true of an image with no `src`: a held page
      // (`PageView`'s `holdFirst`), with nothing drawn yet.
      const loaded = image.complete && image.hasAttribute('src')
      if (!loaded && heard.get(image) !== image.src) return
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

/** Wait for the actual opening artwork, even if the browser loaded it from cache. */
export function whenOpeningImagesReady(
  area: HTMLElement,
  images: () => HTMLImageElement[],
  ready: () => void,
  failed: () => void,
): () => void {
  let stopped = false
  const decoding = new WeakMap<HTMLImageElement, string>()
  const decoded = new WeakMap<HTMLImageElement, string>()
  function stop() {
    stopped = true
    area.removeEventListener('load', hear, true)
    area.removeEventListener('error', hear, true)
  }
  function finish(callback: () => void) {
    if (stopped || !area.isConnected) return
    stop()
    callback()
  }
  function check(event?: Event) {
    const opening = images()
    if (!opening.length) {
      finish(failed)
      return
    }
    for (const image of opening) {
      // A held page (`PageView`'s `holdFirst`) is `complete` with no width, as
      // a broken one is, until it is given its source.
      if (!image.hasAttribute('src')) continue
      const src = image.src
      if (
        (event?.target === image && event.type === 'error') ||
        (image.complete && !image.naturalWidth)
      ) {
        finish(failed)
        return
      }
      if (
        (!image.complete &&
          !(event?.target === image && event.type === 'load')) ||
        decoding.get(image) === src
      )
        continue
      decoding.set(image, src)
      if (!image.decode) {
        decoded.set(image, src)
        continue
      }
      void image.decode().then(
        () => {
          if (stopped || image.src !== src) return
          decoded.set(image, src)
          check()
        },
        () => {
          if (!stopped && image.src === src && images().includes(image))
            finish(failed)
        },
      )
    }
    if (opening.every((image) => decoded.get(image) === image.src)) {
      finish(ready)
    }
  }
  function hear(event: Event) {
    check(event)
  }
  area.addEventListener('load', hear, true)
  area.addEventListener('error', hear, true)
  check()
  return stop
}
