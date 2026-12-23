import { expect, it, onTestFinished } from 'vitest'
import { cdp } from 'vitest/browser'
// Required: the rules under watch reach the page through `index.css`.
import '../src/index.css'

/**
 * A rule with a `:has()` before a subject that names nothing makes Chromium
 * restyle the whole document on every insertion or title write, and a reader's
 * open draws a book of tens of thousands of elements (`docs/notes.md`, "Reader
 * streaming, part 1"). `styles/hasRestyle.css.test.ts` refuses that shape by
 * reading the stylesheets, and is the half CI runs; this asks Chromium itself,
 * so a costly shape that guard does not know is caught too. Only Chromium runs
 * it: no other launch matches its name (`vite.config.ts`).
 */

type TraceEvent = {
  name: string
  args?: { elementCount?: number; beginData?: { frame?: string } }
}

type FrameTree = { frame: { id: string }; childFrames?: FrameTree[] }

const framesIn = ({ frame, childFrames = [] }: FrameTree): string[] => [
  frame.id,
  ...childFrames.flatMap(framesIn),
]

/**
 * The most elements one style update restyled while `change` was made and
 * forced, by Chromium's own count (`UpdateLayoutTree`'s `elementCount` in a
 * DevTools timeline trace): a count, which the machine's load does not move
 * as it moves a time. The trace covers every page the browser has open, and
 * Vitest runs other test files in pages beside this one, so only an update in
 * one of this page's frames is counted.
 */
async function restyled(change: () => void): Promise<number> {
  const session = cdp()
  // The first `send` sets up the server's session for this frame; an `on`
  // sent before it can be given a session of its own, which the trace never
  // reaches (`keptPage.browser.test.tsx`'s `serveCovers`).
  const { frameTree } = await session.send('Page.getFrameTree')
  const frames = new Set(framesIn(frameTree))
  const counts: number[] = []
  const collect = ({ value }: { value: unknown[] }) => {
    for (const event of value as TraceEvent[]) {
      if (event.name !== 'UpdateLayoutTree') continue
      const { elementCount, beginData } = event.args ?? {}
      if (elementCount !== undefined && frames.has(beginData?.frame ?? '')) {
        counts.push(elementCount)
      }
    }
  }
  session.on('Tracing.dataCollected', collect)
  await session.send('Tracing.start', {
    transferMode: 'ReportEvents',
    traceConfig: {
      includedCategories: ['devtools.timeline'],
      excludedCategories: ['*'],
    },
  })
  change()
  void document.body.offsetHeight
  const complete = new Promise<void>((resolve) => {
    const done = () => {
      session.off('Tracing.tracingComplete', done)
      resolve()
    }
    session.on('Tracing.tracingComplete', done)
  })
  await session.send('Tracing.end')
  await complete
  session.off('Tracing.dataCollected', collect)
  // A trace that reached no style update would read as nothing restyled, so
  // one that stopped reaching this frame would pass every case.
  if (counts.length === 0) throw new Error('no style update was traced')
  return Math.max(...counts)
}

it('restyles a handful of elements, not the document, on an insertion or title write under a 60,000-element reader', async () => {
  // A book's text as the reader draws it: blocks of sentences in a flow of
  // `.book-text`, under the route that marks a reader open.
  const route = document.createElement('div')
  route.className = 'reader-route'
  const text = document.createElement('div')
  text.className = 'book-text'
  const flow = document.createElement('div')
  flow.className = 'book-flow'
  flow.dataset.flow = '0'
  text.append(flow)
  const block = document.createElement('p')
  block.setAttribute('data-block', '')
  for (let i = 0; i < 4; i++) {
    const sentence = document.createElement('span')
    sentence.setAttribute('data-sentence', '')
    sentence.textContent = 'a '
    block.append(sentence)
  }
  for (let i = 0; i < 12_000; i++) flow.append(block.cloneNode(true))
  route.append(text)
  document.body.append(route)
  const div = document.createElement('div')
  const title = document.title
  onTestFinished(() => {
    route.remove()
    div.remove()
    document.title = title
  })
  void document.body.offsetHeight

  const counts = {
    'a paragraph': await restyled(() =>
      flow.append(document.createElement('p')),
    ),
    'a div in the body': await restyled(() => document.body.append(div)),
    'a title': await restyled(() => {
      document.title = 'restyle'
    }),
  }
  const limit = document.getElementsByTagName('*').length / 100
  const costly = Object.entries(counts).filter(([, count]) => count >= limit)
  expect(costly).toEqual([])
})
