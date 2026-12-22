import { onTestFinished } from 'vitest'
import { cdp } from 'vitest/browser'
import { sceneGray, type Scene, type ScenePage } from './pageScenes'

/**
 * The contract's `panels` scene, copied: `docs/` is outside what Vite serves
 * the browser project (`server.fs.allow`), so it cannot be imported there.
 */
export const TEST_SCENES: Record<string, Scene> = {
  panels: {
    width: 0.68,
    shapes: [
      { rect: [0.02, 0.02, 0.66, 0.3], ink: 0 },
      { rect: [0.028, 0.028, 0.652, 0.292], ink: 255 },
      { rect: [0.02, 0.33, 0.32, 0.7], ink: 0 },
      { rect: [0.028, 0.338, 0.312, 0.692], ink: 255 },
      { rect: [0.35, 0.33, 0.66, 0.7], ink: 0 },
      { rect: [0.358, 0.338, 0.652, 0.692], ink: 255 },
      { rect: [0.02, 0.73, 0.66, 0.98], ink: 0 },
      { rect: [0.028, 0.738, 0.652, 0.972], ink: 255 },
      { disc: [0.15, 0.16, 0.08], ink: 60 },
      { rect: [0.3, 0.06, 0.55, 0.12], ink: 120 },
      { disc: [0.5, 0.22, 0.05], ink: 30 },
      { rect: [0.06, 0.4, 0.2, 0.62], ink: 90 },
      { disc: [0.24, 0.5, 0.06], ink: 150 },
      { rect: [0.4, 0.38, 0.62, 0.46], ink: 40 },
      { disc: [0.52, 0.58, 0.09], ink: 110 },
      { rect: [0.42, 0.62, 0.48, 0.68], ink: 0 },
      { disc: [0.12, 0.85, 0.07], ink: 70 },
      { rect: [0.25, 0.78, 0.6, 0.82], ink: 20 },
      { rect: [0.3, 0.86, 0.5, 0.95], ink: 130 },
      { disc: [0.58, 0.9, 0.04], ink: 50 },
    ],
  },
}

/** A base64 PNG of the page. */
export async function scenePng(page: ScenePage): Promise<string> {
  const gray = sceneGray(page, TEST_SCENES)
  const canvas = new OffscreenCanvas(page.width, page.height)
  const context = canvas.getContext('2d')
  if (!context) throw new Error('No 2d context')
  const image = context.createImageData(page.width, page.height)
  for (let i = 0; i < gray.data.length; i++) {
    const v = Math.round(gray.data[i])
    image.data.set([v, v, v, 255], i * 4)
  }
  context.putImageData(image, 0, 0)
  const blob = await canvas.convertToBlob({ type: 'image/png' })
  const bytes = new Uint8Array(await blob.arrayBuffer())
  let binary = ''
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary)
}

/**
 * Answers page addresses with generated scenes, at any `w`; a 404 where
 * `pageFor` gives nothing. Resolves to the addresses asked for, added to as
 * each request arrives.
 */
export async function serveScenes(
  pageFor: (edition: string, page: number) => ScenePage | undefined,
): Promise<string[]> {
  const session = cdp()
  const png = new Map<string, Promise<string>>()
  const asked: string[] = []
  const inFlight = new Set<Promise<void>>()
  const answer = async ({
    requestId,
    request,
  }: {
    requestId: string
    request: { url: string }
  }) => {
    asked.push(request.url)
    const found = /\/api\/works\/[^/]+\/([^/]+)\/pages\/(\d+)/.exec(
      new URL(request.url).pathname,
    )
    const page = found
      ? pageFor(decodeURIComponent(found[1]), Number(found[2]))
      : undefined
    let body = btoa('missing page')
    if (page) {
      const key = JSON.stringify(page)
      if (!png.has(key)) png.set(key, scenePng(page))
      body = await (png.get(key) as Promise<string>)
    }
    await session
      .send('Fetch.fulfillRequest', {
        requestId,
        responseCode: page ? 200 : 404,
        responseHeaders: [
          { name: 'Content-Type', value: page ? 'image/png' : 'text/plain' },
          { name: 'Cache-Control', value: 'no-store' },
        ],
        body,
      })
      .catch((error: unknown) => {
        // A request the page abandoned (a navigation, a cancelled image) can no
        // longer be answered; any other failure is a fault in this rig. Errors
        // cross Vitest's RPC as plain objects, so the message is a field.
        const said =
          typeof error === 'object' && error !== null && 'message' in error
            ? String(error.message)
            : String(error)
        if (!/Invalid InterceptionId|Target closed|No target/i.test(said))
          throw error
      })
  }
  const paused = (event: Parameters<typeof answer>[0]) => {
    const answering = answer(event).finally(() => inFlight.delete(answering))
    inFlight.add(answering)
  }
  await session.send('Fetch.disable')
  session.on('Fetch.requestPaused', paused)
  await session.send('Fetch.enable', {
    patterns: [{ urlPattern: '*/api/works/*/pages/*' }],
  })
  onTestFinished(async () => {
    session.off('Fetch.requestPaused', paused)
    // An answer still being made is sent first: once Fetch is off, fulfilling
    // its request fails, and fails the run with every test passed.
    await Promise.allSettled(inFlight)
    await session.send('Fetch.disable')
  })
  return asked
}
