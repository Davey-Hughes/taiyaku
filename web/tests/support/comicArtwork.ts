import { onTestFinished } from 'vitest'
import { cdp } from 'vitest/browser'

/**
 * The limit for a wait on this artwork. Each image is answered from the test's
 * own page through the test runner, there and back, which can outlast the 1 s
 * that `expect.poll` allows by default.
 */
export const ARTWORK_WITHIN = { timeout: 10_000 }

/** Serve distinct artwork at real page URLs, including URLs used by decode probes. */
export async function serveComicArtwork(
  status: (page: number) => number | Promise<number> = () => 200,
) {
  const session = cdp()
  const answer = async ({
    requestId,
    request,
  }: {
    requestId: string
    request: { url: string }
  }) => {
    const index = Number(/\/pages\/(\d+)/.exec(request.url)?.[1])
    const responseCode = await status(index)
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="600" height="900"><rect width="600" height="900" fill="hsl(${index * 47},80%,35%)"/></svg>`
    await session
      .send('Fetch.fulfillRequest', {
        requestId,
        responseCode,
        responseHeaders: [
          {
            name: 'Content-Type',
            value: responseCode === 200 ? 'image/svg+xml' : 'text/plain',
          },
          { name: 'Cache-Control', value: 'no-store' },
        ],
        body: btoa(responseCode === 200 ? svg : 'missing page'),
      })
      .catch(() => {})
  }
  await session.send('Fetch.disable')
  session.on('Fetch.requestPaused', answer)
  await session.send('Fetch.enable', {
    patterns: [{ urlPattern: '*/api/works/*/pages/*' }],
  })
  onTestFinished(async () => {
    session.off('Fetch.requestPaused', answer)
    await session.send('Fetch.disable')
  })
}
