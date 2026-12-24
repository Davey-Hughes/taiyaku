import type { Route } from 'playwright'
import type { BrowserCommand } from 'vitest/node'
import { deferred } from './tests/support/async.ts'

/**
 * Images a browser test serves itself, through Playwright's routing rather
 * than a DevTools session: routing works in Chromium, WebKit and Firefox
 * alike, where a DevTools session is Chromium's alone. A test asks for
 * `/served-image.svg?run=…&image=…&width=…&height=…` and is answered with a
 * grey picture that size. It can read which images it was asked for, in the
 * order the browser asked, and hold an image's bytes back until it lets them
 * go, so an image held is one asked for whose answer has not come.
 */
interface Run {
  asked: string[]
  held: Set<string>
  waiting: Map<string, Route[]>
  stop: () => Promise<void>
}

const runs = new Map<string, Run>()

const shippori = (url: URL) =>
  /shippori-mincho-b1-.*\.woff2$/.test(url.pathname)
interface FontGates {
  text: ReturnType<typeof deferred<void>>
  chrome: ReturnType<typeof deferred<void>>
  stopping: boolean
  active: Set<Promise<void>>
  route: (route: Route) => Promise<void>
}

const fontGates = new Map<string, FontGates>()

const nothing = () => false
const passOn = (route: Route) => route.continue()

async function answer(route: Route) {
  const url = new URL(route.request().url())
  const width = Number(url.searchParams.get('width'))
  const height = Number(url.searchParams.get('height'))
  await route.fulfill({
    status: 200,
    contentType: 'image/svg+xml',
    body: `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}"><rect width="${width}" height="${height}" fill="#888"/></svg>`,
  })
}

/** Registered under the `browser` project's `commands`. */
export const servedImages = {
  holdShippori: (async ({ page, sessionId }) => {
    const gates: FontGates = {
      text: deferred<void>(),
      chrome: deferred<void>(),
      stopping: false,
      active: new Set(),
      async route(route) {
        // The reader preloads this UI face. It can keep the font set loading
        // while the reading face's bytes arrive and change the text layout.
        const held = route.request().url().endsWith('-latin-600-normal.woff2')
        const gate = held ? gates.chrome : gates.text
        const pending = gate.promise.then(() => route.continue())
        gates.active.add(pending)
        try {
          await pending
        } catch (error) {
          if (!gates.stopping) throw error
        } finally {
          gates.active.delete(pending)
        }
      },
    }
    fontGates.set(sessionId, gates)
    await page.route(shippori, gates.route)
  }) satisfies BrowserCommand<[]>,

  releaseShipporiText: (({ sessionId }) => {
    fontGates.get(sessionId)?.text.resolve()
  }) satisfies BrowserCommand<[]>,

  releaseShipporiChrome: (({ sessionId }) => {
    fontGates.get(sessionId)?.chrome.resolve()
  }) satisfies BrowserCommand<[]>,

  stopHoldingShippori: (async ({ page, sessionId }) => {
    const gates = fontGates.get(sessionId)
    if (!gates) return
    fontGates.delete(sessionId)
    gates.stopping = true
    gates.text.resolve()
    gates.chrome.resolve()
    try {
      await page.unroute(shippori, gates.route)
    } finally {
      await Promise.allSettled(gates.active)
    }
  }) satisfies BrowserCommand<[]>,

  /**
   * Keeps requests intercepted, holding none, until `stopIntercepting`.
   * Chromium can let a request through that is made as interception is turned
   * on, so a test that holds one as soon as it is asked for has it on before.
   */
  keepIntercepting: (async ({ page }) => {
    await page.route(nothing, passOn)
  }) satisfies BrowserCommand<[]>,

  stopIntercepting: (async ({ page }) => {
    await page.unroute(nothing, passOn)
  }) satisfies BrowserCommand<[]>,

  /** Answers `run`'s images from now on, holding back those in `held`. */
  serveImages: (async ({ page }, run, held) => {
    const matches = (url: URL) =>
      url.pathname === '/served-image.svg' &&
      url.searchParams.get('run') === run
    const state: Run = {
      asked: [],
      held: new Set(held),
      waiting: new Map(),
      stop: () => page.unroute(matches, heard),
    }
    async function heard(route: Route) {
      const image = new URL(route.request().url()).searchParams.get('image')
      if (image === null) throw new Error('a served image without its number')
      state.asked.push(image)
      if (!state.held.has(image)) return answer(route)
      state.waiting.set(image, [...(state.waiting.get(image) ?? []), route])
    }
    runs.set(run, state)
    await page.route(matches, heard)
  }) satisfies BrowserCommand<[run: string, held: string[]]>,

  /** The images of `run` the browser has asked for so far, in its order. */
  imagesAsked: ((_context, run) => [
    ...(runs.get(run)?.asked ?? []),
  ]) satisfies BrowserCommand<[run: string], string[]>,

  /** `run`'s `image` no longer held: answered now, if asked for already. */
  releaseImage: (async (_context, run, image) => {
    const state = runs.get(run)
    if (!state) throw new Error(`no images served for ${run}`)
    state.held.delete(image)
    const waiting = state.waiting.get(image) ?? []
    state.waiting.delete(image)
    await Promise.all(waiting.map(answer))
  }) satisfies BrowserCommand<[run: string, image: string]>,

  /**
   * `run`'s route removed, and every image still held refused, so no
   * request is left open into the next test.
   */
  stopServingImages: (async (_context, run) => {
    const state = runs.get(run)
    if (!state) return
    runs.delete(run)
    // A request the page has given up on (the reader unmounted) cannot be
    // answered either way, and there is nothing left to answer.
    await Promise.all(
      [...state.waiting.values()]
        .flat()
        .map((route) => route.abort().catch(() => {})),
    )
    await state.stop()
  }) satisfies BrowserCommand<[run: string]>,
}
