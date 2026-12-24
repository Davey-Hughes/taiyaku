/**
 * Settles once every stylesheet the document links has loaded or failed, or is
 * `undefined` where none is still on its way, so a caller need not give up its
 * turn for nothing.
 *
 * A module script waits for the stylesheets linked beside it in Chromium and
 * Firefox, and not in WebKit. One that never answers holds the app back in all
 * three alike.
 */
export function stylesheetsSettled(): Promise<unknown> | undefined {
  if (document.readyState === 'complete') return undefined
  const pending = [
    ...document.querySelectorAll<HTMLLinkElement>('link[rel="stylesheet"]'),
  ].filter((link) => link.sheet === null)
  if (pending.length === 0) return undefined
  const settled = (target: EventTarget, ...events: string[]) =>
    new Promise<void>((resolve) => {
      for (const event of events) {
        target.addEventListener(event, () => resolve(), { once: true })
      }
    })
  return Promise.race([
    Promise.all(pending.map((link) => settled(link, 'load', 'error'))),
    // The page's own end, so that a link with neither a `sheet` nor an event
    // to come cannot hold the app back for good.
    settled(window, 'load'),
  ])
}
