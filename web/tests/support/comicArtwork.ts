import { onTestFinished } from 'vitest'
import { cdp } from 'vitest/browser'
import { intercept } from './intercept'

/**
 * The limit for a wait on this artwork. Each image is answered from the test's
 * own page through the test runner, there and back, which can outlast the 1 s
 * that `expect.poll` allows by default.
 */
export const ARTWORK_WITHIN = { timeout: 10_000 }

/**
 * Serve distinct artwork at real page URLs, including URLs used by decode
 * probes. Every page is 600 by 900 unless `size` says otherwise, which is the
 * shape the strip holds for a page it has not loaded: a case about a page that
 * comes in another shape gives one.
 */
export async function serveComicArtwork(
  status: (page: number, url: string) => number | Promise<number> = () => 200,
  size: (page: number, url: string) => [width: number, height: number] = () => [
    600, 900,
  ],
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
    const responseCode = await status(index, request.url)
    const [w, h] = size(index, request.url)
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}"><rect width="${w}" height="${h}" fill="hsl(${index * 47},80%,35%)"/></svg>`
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
  onTestFinished(await intercept(['*/api/works/*/pages/*'], answer))
}
