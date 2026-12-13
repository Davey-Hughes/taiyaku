import { afterAll, describe, expect, it, vi } from 'vitest'
import { server } from 'vitest/browser'
import type { Book } from '../src/book'
import '../src/index.css'
import { long } from './support/chapters'
import { numberBox } from './support/lineNumber'
import {
  DESKTOP,
  opened,
  pressed,
  settled,
  type View,
} from './support/spreadReader'

/**
 * A verse line that opens a page, in every engine (`IN_EVERY_ENGINE` in
 * `vite.config.ts`): each breaks a compared row's lines, and an interlinear
 * paragraph's, across pages by its own code, so only a run in each sees where
 * a number at a page's top is drawn and where a translation is set.
 */

vi.mock('../src/Account', () => ({ Account: () => null }))

// After every mount is torn down, since a reader saves its place as it goes,
// to the stubbed server rather than the real one.
afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  vi.unstubAllGlobals()
})

/** A phone held upright: compared, its rows stack, under `book.css`'s `max-width: 40rem`. */
const PHONE: View = { name: '390 by 844', width: 390, height: 844 }

/**
 * Stacked on a phone at the sizes a reader most sets, and side by side on a
 * desktop at a size where a row's first line meets a page's foot there.
 */
const CASES = [
  { view: PHONE, size: 18, stacked: true },
  { view: PHONE, size: 40, stacked: true },
  { view: DESKTOP, size: 24, stacked: false },
]

/** `long`'s pair with every block a numbered verse line, so a numbered line opens each page. */
function numbered(): Book {
  const book = long({ length: 360, paired: true, short: true })
  for (const { blocks } of Object.values(book.editions)) {
    blocks.forEach((block, i) => {
      blocks[i] = { ...block, line: 1000 + i }
    })
  }
  return book
}

/** The first box of `block`'s words. */
function firstLine(block: Element): DOMRect {
  const range = document.createRange()
  range.selectNodeContents(block.querySelector('[data-text]') ?? block)
  const first = [...range.getClientRects()].find(
    (rect) => rect.width > 0 && rect.height > 0,
  )
  if (first === undefined) throw new Error('the block draws no text')
  return first
}

/** Frames until `text`'s scroll has held still for three in a row. */
async function still(text: HTMLElement) {
  let last = ''
  let held = 0
  for (let i = 0; i < 60 && held < 3; i++) {
    await settled()
    const now = `${text.scrollLeft},${text.scrollTop}`
    held = now === last ? held + 1 : 0
    last = now
  }
}

/**
 * Where `block`'s number spans down the page, read off the screen: the first
 * and last points, a quarter pixel apart, that hit the block on a line `out`
 * px out from the block's edge (inside its last digit), from two text sizes
 * above its first line to one below it. A page shows only its own part of a
 * number cut by its top edge, so the span's foot, less the whole number's
 * height, is where the number starts.
 */
function numberSpan(
  block: HTMLElement,
  line: DOMRect,
  out: number,
  size: number,
): { top: number; foot: number } {
  const centre = line.left + line.width / 2
  const box = [...block.getClientRects()].find(
    (rect) => rect.left <= centre && centre <= rect.right,
  )
  if (box === undefined)
    throw new Error(`no box of ${block.dataset.pick} holds its first line`)
  const x = box.left - out
  const hits: number[] = []
  for (let y = line.top - 2 * size; y <= line.bottom + size; y += 0.25) {
    if (document.elementFromPoint(x, y) === block) hits.push(y)
  }
  if (hits.length === 0) {
    throw new Error(`no number drawn beside ${block.dataset.pick}`)
  }
  return { top: hits[0], foot: hits[hits.length - 1] }
}

describe.each(CASES)(
  'a compared row opening a page, $view.name, at $size px',
  ({ view, size, stacked }) => {
    it('sets its number whole on that page, beside the line, where it sets one mid-page', async () => {
      const text = await opened(
        view,
        numbered(),
        { mode: 'compare', paged: true },
        { textSize: size, page: 'dark' },
      )
      await document.fonts.ready
      await still(text)
      expect(matchMedia('(max-width: 40rem)').matches, 'rows stacked').toBe(
        stacked,
      )
      const flow = text.querySelector(':scope > .book-flow') as HTMLElement
      const pageTop =
        flow.getBoundingClientRect().top +
        Number.parseFloat(getComputedStyle(flow).paddingTop)
      const shown = text.getBoundingClientRect()
      // A first cell's opening line, numbered, in each row.
      const lines = () =>
        [
          ...text.querySelectorAll<HTMLElement>(
            '.book-row > .book-cell:first-child > [data-line]:first-child',
          ),
        ]
          .map((block) => ({ block, line: firstLine(block) }))
          .filter(({ line }) => {
            const centre = line.left + line.width / 2
            return shown.left < centre && centre < shown.right
          })
      // Read from a line in the page's middle, which no page edge cuts: how
      // far its line's box starts above its words (the line is its block's
      // first, so its box starts with the block), and how far the number's
      // hits start from its box and run.
      const middle = lines().find(({ line }) => line.top > pageTop + 2 * size)
      if (middle === undefined) throw new Error('no numbered line mid-page')
      const { near } = numberBox(middle.block)
      const out = near + 1
      const set = numberSpan(middle.block, middle.line, out, size)
      const lead = middle.block.getBoundingClientRect().top - middle.line.top
      const overhang = set.top - (middle.line.top + lead)
      const height = set.foot - set.top
      const seen: string[] = []
      for (let turn = 0; turn < 16; turn++) {
        for (const { block, line } of lines()) {
          // Its line starts at the page's top, or above it where the engine
          // runs the line across the break.
          const box = line.top + lead
          if (box > pageTop + 0.5 || line.bottom <= pageTop) continue
          const { foot } = numberSpan(block, line, out, size)
          // Its number's box, beside its line's, or at the page's top where
          // the line's box starts above it: whole on the page either way.
          const starts = foot - height - overhang
          const beside = Math.max(box, pageTop)
          const said = `${server.browser}, page ${turn + 1}, line ${block.dataset.line}: number from ${starts.toFixed(2)}, its line's box from ${box.toFixed(2)}, the page from ${pageTop.toFixed(2)}`
          seen.push(said)
          expect(Math.abs(starts - beside), said).toBeLessThanOrEqual(0.5)
        }
        const left = text.scrollLeft
        await pressed('PageDown')
        await still(text)
        if (text.scrollLeft === left) break
      }
      expect(seen.length, 'rows opening a page').toBeGreaterThan(0)
    })
  },
)

/** The foot of `block`'s own words on the page `shown`, its translations left out. */
function wordsFoot(block: HTMLElement, shown: DOMRect): number {
  let foot = Number.NEGATIVE_INFINITY
  const walk = document.createTreeWalker(block, NodeFilter.SHOW_TEXT)
  for (let node = walk.nextNode(); node !== null; node = walk.nextNode()) {
    if (node.parentElement?.closest('[data-aside]')) continue
    const range = document.createRange()
    range.selectNodeContents(node)
    for (const rect of range.getClientRects()) {
      const centre = rect.left + rect.width / 2
      if (rect.height > 0 && shown.left < centre && centre < shown.right) {
        foot = Math.max(foot, rect.bottom)
      }
    }
  }
  return foot
}

describe.each([18, 40])(
  'an interlinear verse line opening a page on a phone, at %i px',
  (size) => {
    it('keeps its translation under its words', async () => {
      const text = await opened(
        PHONE,
        numbered(),
        { mode: 'interlinear', paged: true },
        { textSize: size, page: 'dark' },
      )
      await document.fonts.ready
      await still(text)
      const flow = text.querySelector(':scope > .book-flow') as HTMLElement
      const pageTop =
        flow.getBoundingClientRect().top +
        Number.parseFloat(getComputedStyle(flow).paddingTop)
      const shown = text.getBoundingClientRect()
      let opening = 0
      for (let turn = 0; turn < 16; turn++) {
        for (const block of text.querySelectorAll<HTMLElement>(
          '[data-block][data-line]',
        )) {
          const line = firstLine(block)
          const centre = line.left + line.width / 2
          if (centre <= shown.left || shown.right <= centre) continue
          const under = block.querySelector('.book-interlinear')
          const set = [...(under?.getClientRects() ?? [])].find((rect) => {
            const middle = rect.left + rect.width / 2
            return (
              rect.height > 0 && shown.left < middle && middle < shown.right
            )
          })
          if (set === undefined) continue
          // Page 1's opening line has no break above it, so only a later
          // page's shows where a line that moved leaves its translation.
          if (turn > 0 && line.top < pageTop + size) opening++
          const foot = wordsFoot(block, shown)
          expect(
            set.top,
            `${server.browser}, page ${turn + 1}, line ${block.dataset.line}: its translation from ${set.top.toFixed(2)}, its words to ${foot.toFixed(2)}`,
          ).toBeGreaterThanOrEqual(foot - 0.5)
        }
        const left = text.scrollLeft
        await pressed('PageDown')
        await still(text)
        if (text.scrollLeft === left) break
      }
      expect(opening, 'lines opening a page after the first').toBeGreaterThan(0)
    })
  },
)
