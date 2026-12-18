/** Where a paged book's lines fall against its pages, read off the screen. */
import { settled } from './spreadReader'

/** The page shown, in the viewport's coordinates: its text's top and foot, and the edges of what is shown. */
export interface Page {
  top: number
  foot: number
  left: number
  right: number
}

/** Frames until `text`'s scroll has held still for three in a row. */
export async function still(text: HTMLElement) {
  let last = ''
  let held = 0
  for (let i = 0; i < 60 && held < 3; i++) {
    await settled()
    const now = `${text.scrollLeft},${text.scrollTop}`
    held = now === last ? held + 1 : 0
    last = now
  }
}

/** The first box of `block`'s words. */
export function firstLine(block: Element): DOMRect {
  const range = document.createRange()
  range.selectNodeContents(block.querySelector('[data-text]') ?? block)
  const first = [...range.getClientRects()].find(
    (rect) => rect.width > 0 && rect.height > 0,
  )
  if (first === undefined) throw new Error('the block draws no text')
  return first
}

/** Every box of `block`'s words, on whichever page each is set. */
export function lineRects(block: Element): DOMRect[] {
  const range = document.createRange()
  range.selectNodeContents(block.querySelector('[data-text]') ?? block)
  return [...range.getClientRects()].filter(
    (rect) => rect.width > 0 && rect.height > 0,
  )
}

// A flow's padding is each page's margin, so the visible page sits between
// the first flow's paddings vertically and `text`'s horizontal edges.
export function pageOf(text: HTMLElement): Page {
  const flow = text.querySelector(':scope > .book-flow')
  if (!(flow instanceof HTMLElement)) {
    throw new Error('the book holds no flow')
  }
  const style = getComputedStyle(flow)
  const top =
    flow.getBoundingClientRect().top + Number.parseFloat(style.paddingTop)
  const foot =
    top +
    flow.clientHeight -
    Number.parseFloat(style.paddingTop) -
    Number.parseFloat(style.paddingBottom)
  const shown = text.getBoundingClientRect()
  return { top, foot, left: shown.left, right: shown.right }
}

// Columns sit side by side, so a box's horizontal centre places it on its
// page regardless of height.
export function onPage(rect: DOMRect, page: Page): boolean {
  const centre = rect.left + rect.width / 2
  return page.left < centre && centre < page.right
}
