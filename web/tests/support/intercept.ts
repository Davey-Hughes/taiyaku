import { cdp } from 'vitest/browser'

/** A request Chromium holds until it is answered. */
export type Paused = { requestId: string; request: { url: string } }

/** Asked for by `intercept`'s stop alone. */
const LAST = '/last-intercepted-request'

// Kept from before a test stubs it.
const nativeFetch = window.fetch.bind(window)

/**
 * Hands `paused` every request that matches one of `patterns`, held by
 * Chromium until it is answered. Returns what ends it, for `onTestFinished`,
 * which hands its hook the test's context: hence `answered` is given here. It
 * is waited for before the end. A request still held then goes to the server.
 */
export async function intercept(
  patterns: string[],
  paused: (event: Paused) => void,
  answered?: () => Promise<unknown>,
): Promise<() => Promise<void>> {
  const session = cdp()
  const hear = (event: Paused) => {
    if (!event.request.url.endsWith(LAST)) return paused(event)
    session
      .send('Fetch.fulfillRequest', {
        requestId: event.requestId,
        responseCode: 204,
      })
      // Where a test intercepts twice both hear it, and the second is refused.
      .catch(() => {})
  }
  const take = (urls: string[]) =>
    session.send('Fetch.enable', {
      patterns: urls.map((urlPattern) => ({ urlPattern })),
    })
  session.on('Fetch.requestPaused', hear)
  await take(patterns)
  return async () => {
    // Chromium loses a request it is still pausing when `Fetch.disable`
    // arrives, and later images of its address wait on it for ever
    // (docs/notes.md, "A request lost as a test ends, and other browser
    // tests"). So no more are taken but one, and once that one is held, so is
    // every request made before it.
    try {
      await take([`*${LAST}`])
      await nativeFetch(LAST)
      await answered?.()
    } finally {
      session.off('Fetch.requestPaused', hear)
      await session.send('Fetch.disable')
    }
  }
}
