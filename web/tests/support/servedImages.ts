import { commands } from 'vitest/browser'

/**
 * The browser side of `browserCommands.ts`'s `servedImages`: a test's images
 * served by Playwright's routing, which every engine the browser project runs
 * has, where a DevTools session is Chromium's alone. A test serves a `run` of
 * its own, at `/served-image.svg?run=…&image=…&width=…&height=…`.
 */
declare module 'vitest/browser' {
  interface BrowserCommands {
    serveImages: (run: string, held: string[]) => Promise<void>
    imagesAsked: (run: string) => Promise<string[]>
    releaseImage: (run: string, image: string) => Promise<void>
    stopServingImages: (run: string) => Promise<void>
  }
}

/**
 * The limit for a wait on `asked`. Each answer is a trip through the test
 * runner, which can outlast the 1 s that `expect.poll` and `vi.waitFor` allow
 * by default.
 */
export const ASKED_WITHIN = { timeout: 10_000 }

export const servedImages = {
  /** `run`'s images answered from now on, the bytes of those `held` kept back. */
  serve: (run: string, held: number[]) =>
    commands.serveImages(run, held.map(String)),
  /** The images of `run` the browser has asked for, in the order it asked. */
  asked: async (run: string) => (await commands.imagesAsked(run)).map(Number),
  /** `image`'s bytes let go: sent now if it was asked for, as asked after. */
  release: (run: string, image: number) =>
    commands.releaseImage(run, String(image)),
  /** `run` no longer served, and every image still held refused. */
  stop: (run: string) => commands.stopServingImages(run),
}
