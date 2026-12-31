/**
 * What a two-page spread, or a page alone, shows, measured on the screen: the
 * two pages' boxes, what each holds, the line boxes in sight and the
 * characters a place names. Never computed from `bookPages.ts`, so a test of
 * that arithmetic does not grade it by itself.
 */

import { expect } from 'vitest'

/** A line box of a block's own words: its id, the same on every spread it might show on, and whether it is a reading. */
export interface Line {
  id: string
  rect: DOMRect
  reading: boolean
}

/**
 * The two pages' content boxes on screen. A spread is `text`'s
 * `clientWidth` and a page's pitch half of it; each page starts from the
 * box's start edge (left horizontally, right when vertical) and a page's
 * padding there, a pitch further for the second, and is a pitch less a
 * gutter of twice that padding. The padding is the first flow's, each flow
 * being a page wide.
 * The first page is the left one horizontally and the right one when
 * vertical. `spine` is the middle of the gutter.
 */
export function pageBoxes(text: HTMLElement): {
  first: DOMRect
  second: DOMRect
  spine: number
} {
  const box = text.getBoundingClientRect()
  const vertical = getComputedStyle(text).writingMode.startsWith('vertical')
  const padded = text.querySelector<HTMLElement>(':scope > .book-flow') ?? text
  const style = getComputedStyle(padded)
  const pad = Number.parseFloat(
    vertical ? style.paddingRight : style.paddingLeft,
  )
  const pitch = text.clientWidth / 2
  const width = pitch - 2 * pad
  const above = Number.parseFloat(style.paddingTop)
  const height =
    text.clientHeight - above - Number.parseFloat(style.paddingBottom)
  const page = (k: number) =>
    new DOMRect(
      vertical
        ? box.right - pad - k * pitch - width
        : box.left + pad + k * pitch,
      box.top + above,
      width,
      height,
    )
  const first = page(0)
  const second = page(1)
  const spine = vertical
    ? (second.right + first.left) / 2
    : (first.right + second.left) / 2
  return { first, second, spine }
}

/**
 * The page, from 0, that `rect` starts on: how far its start lies from the
 * start of `text`'s box along the axis the pages follow one another on,
 * plus how far the text is scrolled along it, in pages. A page is the box's
 * width, or its height where vertical pages run down, and on a spread half
 * the box's width; a vertical spread's pages run leftward from its right
 * edge. Read off the screen alone, never from `bookPages.ts`.
 */
export function rectPage(text: HTMLElement, rect: DOMRect): number {
  const box = text.getBoundingClientRect()
  const vertical = getComputedStyle(text).writingMode.startsWith('vertical')
  const spread = text.dataset.spread !== undefined
  if (vertical && !spread) {
    return Math.floor((rect.top - box.top + text.scrollTop) / text.clientHeight)
  }
  const along = vertical
    ? box.right - rect.right + Math.abs(text.scrollLeft)
    : rect.left - box.left + text.scrollLeft
  return Math.floor(along / (spread ? text.clientWidth / 2 : text.clientWidth))
}

/** Whether boxes `a` and `b` overlap, more than by a shared edge. */
export const meets = (a: DOMRect, b: DOMRect) =>
  a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom

/**
 * Whether `rect` lies inside `box`, by at most `hair` over an edge: a
 * scroll lands on a whole pixel, and a line can sit a fraction past one.
 */
export function inside(rect: DOMRect, box: DOMRect, hair = 0.5): boolean {
  return (
    rect.left >= box.left - hair &&
    rect.right <= box.right + hair &&
    rect.top >= box.top - hair &&
    rect.bottom <= box.bottom + hair
  )
}

/** The line boxes of `text`'s words (`lines`) that meet its box. */
export function linesShown(text: HTMLElement): Line[] {
  const box = text.getBoundingClientRect()
  return lines(text).filter((line) => meets(line.rect, box))
}

/**
 * The ids of every line of `text`'s words, shown or not: what the spreads
 * from the first to the last show between them.
 */
export function everyLine(text: HTMLElement): string[] {
  return lines(text).map((line) => line.id)
}

/**
 * The line boxes of every `[data-text]` text node, a reading's (`rt`)
 * flagged and a reading's brackets (`rp`) passed over. A line's id is its
 * block, its text node in the block's words and its line in that node, so it
 * names the same line whichever spread is shown.
 */
function lines(text: HTMLElement): Line[] {
  const range = document.createRange()
  const found: Line[] = []
  for (const words of text.querySelectorAll('[data-text]')) {
    const block = words.closest('[data-block]')?.getAttribute('data-block')
    const walker = document.createTreeWalker(words, NodeFilter.SHOW_TEXT)
    for (
      let node = walker.nextNode(), n = 0;
      node;
      node = walker.nextNode(), n++
    ) {
      const parent = node.parentElement
      if (!node.textContent?.trim() || parent?.closest('rp')) continue
      const reading = parent?.closest('rt') != null
      range.selectNodeContents(node)
      const rects = [...range.getClientRects()].filter(
        (rect) => rect.width > 0 && rect.height > 0,
      )
      rects.forEach((rect, line) => {
        found.push({ id: `${block}:${n}:${line}`, rect, reading })
      })
    }
  }
  return found
}

/**
 * The ids of the lines shown on each spread, from the one showing to the
 * last: `step` turns until the scroll stops moving. It is given the lines
 * shown, since finding them measures every line of the book. Capped, so a turn
 * that never stops fails here rather than turning on past the test's end.
 */
export async function everySpread(
  text: HTMLElement,
  step: (shown: Line[]) => Promise<void>,
): Promise<string[][]> {
  const spreads: string[][] = []
  for (let turns = 0; turns < 1000; turns++) {
    const shown = linesShown(text)
    spreads.push(shown.map((line) => line.id))
    const left = text.scrollLeft
    const top = text.scrollTop
    await step(shown)
    if (text.scrollLeft === left && text.scrollTop === top) return spreads
  }
  throw new Error('the scroll moved on every one of 1000 turns')
}

/**
 * What each page of the spread showing holds, named by page as
 * `pageImages` numbers them: each page image by its alt, `page N`, and its
 * block of text as page `textPage`; '' for an empty page.
 */
export function facing(text: HTMLElement, textPage: number): [string, string] {
  const { first, second } = pageBoxes(text)
  return [on(text, textPage, first), on(text, textPage, second)]
}

/** The reader's items in reading order: every flow's children, blocks and figures. */
export const itemsOf = (text: HTMLElement): HTMLElement[] => [
  ...text.querySelectorAll<HTMLElement>(':scope > .book-flow > *'),
]

/**
 * What `box` shows of a book `pageImages` makes, named as `facing` names
 * it, or '' for nothing.
 */
export function on(text: HTMLElement, textPage: number, box: DOMRect): string {
  return itemsOf(text)
    .flatMap((child) => {
      const label = child.matches('[data-page-image]')
        ? child.querySelector('img')?.alt
        : child.matches('[data-block]')
          ? `page ${textPage}`
          : undefined
      return label && meets(child.getBoundingClientRect(), box) ? [label] : []
    })
    .join(', ')
}

/** A line box written out, for a failure to name where it lies. */
export const at = (rect: DOMRect) =>
  `${rect.left.toFixed(1)}–${rect.right.toFixed(1)} × ${rect.top.toFixed(1)}–${rect.bottom.toFixed(1)}`

/**
 * A character of a block's own words, named by its block and its place in
 * them, so it is found again after a step lays the text out afresh.
 */
export interface Spot {
  block: string
  at: number
}

/** The text nodes of block `block`'s own words, in order. */
export function wordsIn(text: HTMLElement, block: string): Text[] {
  const words = text.querySelector(`[data-block="${block}"] > [data-text]`)
  if (!words) return []
  const walker = document.createTreeWalker(words, NodeFilter.SHOW_TEXT)
  const found: Text[] = []
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    found.push(node as Text)
  }
  return found
}

/** The box of the character at `spot`, or none where it is not drawn. */
export function boxAt(text: HTMLElement, spot: Spot): DOMRect | undefined {
  let left = spot.at
  for (const node of wordsIn(text, spot.block)) {
    if (left < node.length) {
      const range = document.createRange()
      range.setStart(node, left)
      range.setEnd(node, left + 1)
      return range.getClientRects()[0]
    }
    left -= node.length
  }
  return undefined
}

/** Whether the character at `spot` is on the spread, or the page, showing. */
export const showing = (text: HTMLElement, spot: Spot) => {
  const box = boxAt(text, spot)
  return box !== undefined && meets(box, text.getBoundingClientRect())
}

/**
 * The first character of a block's words on the spread or the page showing:
 * on a spread, its first page's, or the second's where the first has none.
 */
export function firstShown(text: HTMLElement): Spot {
  const box = text.getBoundingClientRect()
  const range = document.createRange()
  for (const words of text.querySelectorAll('[data-block] > [data-text]')) {
    const block = words.parentElement?.getAttribute('data-block') ?? ''
    let at = 0
    for (const node of wordsIn(text, block)) {
      range.selectNodeContents(node)
      if ([...range.getClientRects()].some((rect) => meets(rect, box))) {
        for (let i = 0; i < node.length; i++) {
          range.setStart(node, i)
          range.setEnd(node, i + 1)
          const rect = range.getClientRects()[0]
          if (rect && rect.width > 0 && meets(rect, box)) {
            return { block, at: at + i }
          }
        }
      }
      at += node.length
    }
  }
  throw new Error('no words showing')
}

/** One page paged: the page's content box on screen, `text`'s box less its first flow's padding. */
function pageBox(text: HTMLElement): DOMRect {
  const flow = text.querySelector<HTMLElement>(':scope > .book-flow') ?? text
  const style = getComputedStyle(flow)
  const pad = (side: 'Left' | 'Right' | 'Top' | 'Bottom') =>
    Number.parseFloat(style[`padding${side}`])
  const box = text.getBoundingClientRect()
  return new DOMRect(
    box.left + pad('Left'),
    box.top + pad('Top'),
    box.width - pad('Left') - pad('Right'),
    box.height - pad('Top') - pad('Bottom'),
  )
}

/**
 * Expects the page showing, one page paged and horizontal, to be the page
 * `rect` is on: the scroll at that page's very start, and all of `rect`
 * inside the page's content box. Throws on a vertical text or a spread, whose
 * pages it does not measure.
 */
export function expectOnPage(text: HTMLElement, rect: DOMRect) {
  if (text.dataset.vertical !== undefined || text.dataset.spread !== undefined)
    throw new Error('expectOnPage takes one horizontal page')
  expect(text.scrollLeft / text.clientWidth, 'the page shown').toBe(
    rectPage(text, rect),
  )
  const page = pageBox(text)
  expect(inside(rect, page), `${at(rect)} inside ${at(page)}`).toBe(true)
}

/**
 * One page paged, turned on by `step` from the page showing until a turn
 * moves nothing: the lines each page shows, every line shown that is not
 * wholly inside the page's content box (the text's box less its first
 * flow's padding), and every turn that moved the scroll by anything but one
 * page, the text's own width, or its height where vertical pages run down.
 */
export async function everyPage(
  text: HTMLElement,
  step: () => void | Promise<void>,
): Promise<{ pages: string[][]; astray: string[]; turns: string[] }> {
  const vertical = getComputedStyle(text).writingMode.startsWith('vertical')
  const along = () => (vertical ? text.scrollTop : text.scrollLeft)
  const length = vertical ? text.clientHeight : text.clientWidth
  const pages: string[][] = []
  const astray: string[] = []
  const turns: string[] = []
  for (let k = 0; k < 1000; k++) {
    const page = pageBox(text)
    const shown = linesShown(text)
    pages.push(shown.map((line) => line.id))
    astray.push(
      ...shown
        .filter((line) => !inside(line.rect, page))
        .map((line) => `${line.id} at ${at(line.rect)}, page ${at(page)}`),
    )
    const from = along()
    await step()
    if (along() === from) return { pages, astray, turns }
    if (along() - from !== length) {
      turns.push(`from ${from} to ${along()}, a page ${length}`)
    }
  }
  throw new Error('the scroll moved on every one of 1000 turns')
}

/**
 * How far `text`'s scroll lies off the nearest whole spread, where that is
 * under a pixel: Firefox lands a scroll on a device pixel, and the runner
 * draws the test's frame scaled down to fit its window, so there it can land
 * a fraction of a pixel off the one asked for. Further off than that is a
 * spread landing wrong, which counts for nothing here, so a test sees it.
 * Vertical text scrolls leftward, its `scrollLeft` running from 0 negative,
 * so the scroll is measured by its size.
 */
export function snap(text: HTMLElement): number {
  const along = Math.abs(text.scrollLeft)
  const spread = Math.round(along / text.clientWidth)
  const off = Math.abs(along - spread * text.clientWidth)
  return off < 1 ? off : 0
}
