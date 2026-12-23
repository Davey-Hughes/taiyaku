import { expect, it } from 'vitest'
import { cdp } from 'vitest/browser'
import { intercept } from './intercept'

const SVG =
  '<svg xmlns="http://www.w3.org/2000/svg" width="3" height="4"></svg>'

/** An image of `src`, and whether it has loaded or failed. */
function asked(src: string) {
  const image = new Image()
  const settled = new Promise<void>((done) => {
    image.onload = image.onerror = () => done()
  })
  image.src = src
  return settled
}

it('leaves no request waiting when it ends as they are made', async () => {
  const session = cdp()
  for (let round = 0; round < 5; round++) {
    const stop = await intercept(['*/intercepted-*'], ({ requestId }) => {
      session
        .send('Fetch.fulfillRequest', {
          requestId,
          responseCode: 200,
          responseHeaders: [{ name: 'Content-Type', value: 'image/svg+xml' }],
          body: btoa(SVG),
        })
        // One still held at the end is not this test's to answer.
        .catch(() => {})
    })
    let waiting = 0
    const images = Array.from({ length: 200 }, async (_, i) => {
      waiting++
      await asked(`/intercepted-${round}-${i}.svg`)
      waiting--
    })
    await stop()
    await Promise.race([
      Promise.all(images),
      new Promise((done) => setTimeout(done, 2000)),
    ])
    expect(waiting, `images still waiting, round ${round}`).toBe(0)
  }
})
