import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { contents } from '../src/book'
import {
  anchorOf,
  bookEndView,
  bringIntoSight,
  cancelTurn,
  keepsRead,
  kept,
  matchShows,
  movesAnchor,
  pagedTurnEdges,
  pagesOf,
  placeBookEnd,
  readingAt,
  readPlaced,
  resumeBlock,
  show,
  shows,
  showsBookEnd,
  takeSlideLanding,
  topBlock,
  topOf,
  turn,
  turning,
  turnWithResult,
  whole,
  wordNodes,
} from '../src/bookPages'

describe('turn outcomes', () => {
  function turnable(paged: boolean, pages: number) {
    const text = document.createElement('div')
    if (paged) text.dataset.paged = ''
    Object.defineProperties(text, {
      clientWidth: { value: 600 },
      clientHeight: { value: 600 },
      scrollWidth: { value: pages * 600 },
      scrollHeight: { value: pages * 600 },
    })
    text.scrollTo = (options?: ScrollToOptions | number) => {
      if (!options || typeof options === 'number') return
      const { left, top, behavior } = options
      if (behavior === 'smooth') return
      if (left !== undefined) text.scrollLeft = left
      if (top !== undefined) text.scrollTop = top
    }
    text.scrollBy = (options?: ScrollToOptions | number) => {
      if (!options || typeof options === 'number') return
      const { top = 0 } = options
      text.scrollTop = Math.min((pages - 1) * 600, text.scrollTop + top)
    }
    return text
  }

  it('reports arrival separately from an attempt past either edge', () => {
    const text = turnable(true, 2)
    expect(turnWithResult(text, -1)).toBe('boundary')
    expect(turnWithResult(text, 1)).toBe('moved')
    expect(text.scrollLeft).toBe(600)
    expect(turnWithResult(text, 1)).toBe('boundary')
  })

  it('takes a turn’s scrolls for its own until the text is there, and no scroll past it or after it', () => {
    const text = turnable(true, 9)
    expect(turning(text), 'before any turn').toBe(false)
    turnWithResult(text, 1)
    expect(turning(text), 'at the page turned to').toBe(true)
    expect(turning(text), 'heard again').toBe(false)

    turnWithResult(text, 1)
    text.scrollLeft = 5 * 600
    expect(turning(text), 'past the page turned to').toBe(false)

    turnWithResult(text, 1)
    show(text, 0)
    expect(turning(text), 'placed since the turn').toBe(false)

    text.scrollLeft = 0
    turnWithResult(text, 1, 'slide')
    text.scrollLeft = 200
    expect(turning(text), 'sliding').toBe(true)
    // A second turn cuts the slide short, a page past where it was going.
    turnWithResult(text, 1, 'slide')
    expect(text.scrollLeft).toBe(2 * 600)
    expect(turning(text), 'two pages turned').toBe(true)

    turnWithResult(text, 6, 'slide')
    text.scrollLeft = 7 * 600
    // At the last page, a repeat ends the slide there.
    turnWithResult(text, 1, 'slide')
    expect(text.scrollLeft).toBe(8 * 600)
    expect(turning(text), 'the slide ended at the last page').toBe(true)

    turnWithResult(text, -1)
    expect(turning(text), 'back a page').toBe(true)
    turnWithResult(text, 1)
    // Pressed again before the scroll onto the last page is heard.
    expect(turnWithResult(text, 1)).toBe('boundary')
    expect(turning(text), 'pressed twice onto the last page').toBe(true)
    expect(turnWithResult(text, 1)).toBe('boundary')
    expect(turning(text), 'pressed at the last page').toBe(false)

    // Vertical, one page after another, the text is turned downward.
    const down = turnable(true, 9)
    down.dataset.vertical = ''
    turnWithResult(down, 1)
    down.scrollTop = 5 * 600
    expect(turning(down), 'past the page turned down to').toBe(false)
  })

  it('reports the forward edge on a single page', () => {
    expect(turnWithResult(turnable(true, 1), 1)).toBe('boundary')
  })

  it('reads the current spread edge without moving or counting the spacer', () => {
    const text = turnable(true, 5)
    text.dataset.spread = ''
    const tail = document.createElement('p')
    flowIn(text).append(tail)
    let end = 660
    tail.getBoundingClientRect = () =>
      new DOMRect(end - text.scrollLeft - 30, 0, 30, 20)
    tail.getClientRects = () =>
      [tail.getBoundingClientRect()] as unknown as DOMRectList
    text.scrollLeft = 600
    expect(pagedTurnEdges(text)).toEqual({ atStart: false, atEnd: true })
    end = 1260
    expect(pagedTurnEdges(text)).toEqual({ atStart: false, atEnd: false })
    expect(text.scrollLeft).toBe(600)
  })

  it('snaps a slide settling onto the edge without reporting a boundary', () => {
    const text = turnable(true, 2)
    expect(turnWithResult(text, 1, 'slide')).toBe('moved')
    expect(turnWithResult(text, 1, 'slide')).toBe('in-flight')
    expect(text.scrollLeft).toBe(600)
    expect(turnWithResult(text, 1, 'slide')).toBe('boundary')
  })

  it('reports the edge from the scroll position before moving', () => {
    const text = turnable(false, 2)
    expect(turnWithResult(text, -1)).toBe('boundary')
    expect(turnWithResult(text, 1)).toBe('moved')
    expect(turnWithResult(text, 1)).toBe('moved')
    expect(turnWithResult(text, 1)).toBe('boundary')
  })
})

/**
 * `bookPages.ts`'s places, on a laid-out text jsdom cannot lay out: twenty
 * characters to a page 600 px wide, or to a line 20 px high when scrolled,
 * each character 30 px wide, counted through the book's words and past any
 * aside set among them. `bookPages.browser.test.tsx` checks the same against
 * a real layout.
 */

const PER = 20
const WIDE = 30
const PAGE = 600
const TALL = 400

const realRects = Range.prototype.getClientRects
const realRangeBox = Range.prototype.getBoundingClientRect
afterEach(() => {
  Range.prototype.getClientRects = realRects
  if (realRangeBox) Range.prototype.getBoundingClientRect = realRangeBox
  else Reflect.deleteProperty(Range.prototype, 'getBoundingClientRect')
  document.body.replaceChildren()
  vi.unstubAllGlobals()
})

/** A flow appended to `text`, which the reader draws its items in (`flowsIn`). */
function flowIn(text: HTMLElement): HTMLElement {
  const flow = document.createElement('div')
  flow.className = 'book-flow'
  flow.dataset.flow = String(text.children.length)
  text.append(flow)
  return flow
}

it('cannot observe or place an ending without rendered geometry', () => {
  const root = document.createElement('div')
  flowIn(root).innerHTML = '<p data-block="0"><span data-text>End.</span></p>'
  document.body.append(root)
  expect(showsBookEnd(root, 'en')).toBe(false)
  expect(placeBookEnd(root, 'en')).toBe(false)
})

/** A bordered scrollport with fixture boxes in content coordinates. jsdom
 * supplies the DOM and computed styles, but cannot lay out glyphs or images. */
function endLayout(html: string) {
  const root = document.createElement('div')
  flowIn(root).innerHTML = html
  root.style.visibility = 'visible'
  const reader = document.createElement('div')
  reader.className = 'book-reader'
  reader.append(root)
  document.body.append(reader)
  Object.defineProperties(root, {
    clientWidth: { value: 300 },
    clientHeight: { value: 100 },
    clientLeft: { value: 4 },
    clientTop: { value: 6 },
  })
  root.getBoundingClientRect = () => new DOMRect(0, 0, 320, 120)
  root.scrollTo = ((to: ScrollToOptions) => {
    if (to.left !== undefined) root.scrollLeft = to.left
    if (to.top !== undefined) root.scrollTop = to.top
  }) as typeof root.scrollTo
  const toView = ({ x, y, width, height }: DOMRect) =>
    new DOMRect(x - root.scrollLeft, y - root.scrollTop, width, height)
  const glyphs = new Map<Node, Map<number, DOMRect>>()
  Range.prototype.getClientRects = function (this: Range) {
    const rect = glyphs.get(this.startContainer)?.get(this.startOffset)
    return (rect ? [toView(rect)] : []) as unknown as DOMRectList
  }
  Range.prototype.getBoundingClientRect = () => new DOMRect()
  return {
    root,
    reader,
    glyph(selector: string, offset: number, rect: DOMRect) {
      const node = root.querySelector(selector)?.firstChild as Text
      const offsets = glyphs.get(node) ?? new Map()
      offsets.set(offset, rect)
      glyphs.set(node, offsets)
    },
    box(element: Element, rect: DOMRect) {
      element.getBoundingClientRect = () => toView(rect)
      element.getClientRects = () => [toView(rect)] as unknown as DOMRectList
    },
  }
}

function imageDimensions(
  image: HTMLImageElement,
  complete: boolean,
  naturalWidth = 0,
  naturalHeight = 0,
) {
  Object.defineProperties(image, {
    complete: { configurable: true, value: complete },
    naturalWidth: { configurable: true, value: naturalWidth },
    naturalHeight: { configurable: true, value: naturalHeight },
  })
}

describe('EPUB end geometry', () => {
  it('places the final glyph before trailing Unicode controls and peeks', () => {
    const { root, glyph } = endLayout(
      '<p data-block="0"><span data-text><b>FIN!\u{e007f}\u2063 </b>' +
        '<i>\u034f</i><span data-aside>Peek<img class="book-inline-image"></span>' +
        '</span></p><div>Not a book block</div>',
    )
    root.dataset.edition = 'en'
    glyph('b', 0, new DOMRect(12, 32, 8, 16))
    glyph('b', 3, new DOMRect(52, 240.25, 8, 16))
    glyph('[data-aside]', 3, new DOMRect(12, 340, 8, 16))

    expect(bookEndView(root, 'en')).toBe('away')
    expect(bookEndView(root, 'ja')).toBe('unavailable')
    expect(placeBookEnd(root, 'ja')).toBe(false)
    expect(root.scrollTop).toBe(0)
    expect(placeBookEnd(root, 'en')).toBe(true)
    expect(root.scrollTop).toBe(151)
    expect(showsBookEnd(root, 'en')).toBe(true)

    root.scrollTop = 149
    expect(bookEndView(root, 'en')).toBe('away')
    root.scrollTop = 251
    expect(bookEndView(root, 'en')).toBe('past')
    expect(showsBookEnd(root, 'en')).toBe(false)
  })

  it('ends at the selected comparison column even when its companion continues', () => {
    const { root, glyph } = endLayout(
      '<div data-block="0"><div data-column="en"><p data-pick="left:0"><b>End.</b></p>' +
        '<p>Not edition content</p><p data-pick="left:1"> \u2063</p></div>' +
        '<div data-column="ja"></div></div>' +
        '<div data-block="2"><div data-column="ja"><p data-pick="right:2">終</p></div></div>',
    )
    root.dataset.compared = ''
    root.dataset.paged = ''
    glyph('b', 3, new DOMRect(340, 30, 8, 16))
    glyph('[data-pick="right:2"]', 0, new DOMRect(675, 30, 8, 16))

    expect(placeBookEnd(root, 'missing')).toBe(false)
    expect(placeBookEnd(root, 'en')).toBe(true)
    expect(root.scrollLeft).toBe(300)
    expect(bookEndView(root, 'en')).toBe('shown')
    expect(bookEndView(root, 'ja')).toBe('away')
    expect(placeBookEnd(root, 'ja')).toBe(true)
    expect(root.scrollLeft).toBe(600)
    expect(bookEndView(root, 'en')).toBe('past')
    expect(bookEndView(root, 'ja')).toBe('shown')
  })

  it('places the leftward end of scrolled vertical text', () => {
    const { root, glyph } = endLayout('<p><span data-text>終</span></p>')
    root.dataset.vertical = ''
    glyph('[data-text]', 0, new DOMRect(-40.5, 35, 14, 12))
    expect(bookEndView(root, 'ja')).toBe('away')
    expect(placeBookEnd(root, 'ja')).toBe(true)
    expect(root.scrollLeft).toBe(-45)
    expect(bookEndView(root, 'ja')).toBe('shown')
  })

  it('rejects an end in the border or scrollbar instead of the scrollport', () => {
    const { root, glyph } = endLayout('<p><span data-text>End.</span></p>')
    glyph('[data-text]', 3, new DOMRect(304, 30, 10, 16))
    expect(bookEndView(root, 'en')).toBe('unavailable')
    glyph('[data-text]', 3, new DOMRect(303, 30, 10, 16))
    expect(bookEndView(root, 'en')).toBe('shown')
  })

  it('cannot place or observe a hidden or undrawn terminal glyph', () => {
    const { root, glyph } = endLayout(
      '<p><span data-text style="visibility:hidden">End.</span></p>',
    )
    glyph('[data-text]', 3, new DOMRect(12, 30, 10, 16))
    expect(bookEndView(root, 'en')).toBe('unavailable')
    expect(placeBookEnd(root, 'en')).toBe(false)
    root.querySelector('span')!.style.visibility = 'visible'
    expect(bookEndView(root, 'en')).toBe('shown')
    glyph('[data-text]', 3, new DOMRect(12, 30, 0, 16))
    expect(bookEndView(root, 'en')).toBe('unavailable')
    expect(placeBookEnd(root, 'en')).toBe(false)
  })

  it('can place a staged ending without treating hidden text as end evidence', () => {
    const { root, glyph } = endLayout(
      '<p><span data-text style="visibility:hidden">End.</span></p>',
    )
    glyph('[data-text]', 3, new DOMRect(25, 242, 8, 15))
    expect(placeBookEnd(root, 'en', { allowHidden: true })).toBe(true)
    expect(root.scrollTop).toBe(151)
    expect(bookEndView(root, 'en')).toBe('unavailable')
  })

  it('counts only chrome that is visible and overlaps the terminal glyph', () => {
    const { root, reader, glyph } = endLayout(
      '<p><span data-text>End.</span></p>',
    )
    glyph('[data-text]', 3, new DOMRect(140, 90, 10, 12))
    reader.dataset.panel = ''
    const bar = document.createElement('div')
    bar.className = 'reader-bottom-bar'
    bar.style.cssText = 'visibility: visible; opacity: 0'
    bar.getBoundingClientRect = () => new DOMRect(4, 90, 300, 16)
    const panel = document.createElement('div')
    panel.className = 'docked-panel'
    panel.style.cssText = 'visibility: visible; opacity: 1'
    panel.getBoundingClientRect = () => new DOMRect(304, 6, 90, 100)
    reader.append(bar, panel)

    expect(bookEndView(root, 'en')).toBe('shown')
    bar.style.opacity = '1'
    expect(bookEndView(root, 'en')).toBe('covered')
    expect(showsBookEnd(root, 'en')).toBe(false)
    bar.style.visibility = 'hidden'
    expect(bookEndView(root, 'en')).toBe('shown')
    panel.getBoundingClientRect = () => new DOMRect(135, 6, 90, 100)
    expect(bookEndView(root, 'en')).toBe('covered')
    reader.removeAttribute('data-panel')
    expect(bookEndView(root, 'en')).toBe('shown')
  })

  it('places a pending plate by its holder and proves only the loaded artwork', () => {
    const { root, box } = endLayout(
      '<p><span data-text>End.</span></p><figure data-figure>' +
        '<img style="object-fit: contain"></figure>',
    )
    const figure = root.querySelector('figure')!
    const image = root.querySelector('img')!
    box(figure, new DOMRect(4, 140, 300, 200))
    box(image, new DOMRect(4, 140, 300, 200))
    imageDimensions(image, false)
    expect(bookEndView(root, 'en')).toBe('away')
    expect(placeBookEnd(root, 'en')).toBe(true)
    expect(root.scrollTop).toBe(234)
    expect(bookEndView(root, 'en')).toBe('pending')
    expect(showsBookEnd(root, 'en')).toBe(false)
    root.scrollTop = 340
    expect(bookEndView(root, 'en')).toBe('past')

    root.scrollTop = 234
    imageDimensions(image, true)
    expect(bookEndView(root, 'en')).toBe('unavailable')
    imageDimensions(image, true, 300, 60)
    expect(placeBookEnd(root, 'en')).toBe(true)
    expect(root.scrollTop).toBe(164)
    expect(showsBookEnd(root, 'en')).toBe(true)
    image.style.visibility = 'hidden'
    expect(bookEndView(root, 'en')).toBe('unavailable')
  })

  it('uses inline art only when it follows the edition’s last words', () => {
    const { root, box, glyph } = endLayout(
      '<p><span data-text><b>End.</b><img class="book-inline-image"></span></p>',
    )
    const image = root.querySelector('img')!
    box(image, new DOMRect(30, 160, 60, 40))
    imageDimensions(image, true, 60, 40)
    glyph('b', 3, new DOMRect(12, 20, 10, 16))
    expect(bookEndView(root, 'en')).toBe('away')
    expect(placeBookEnd(root, 'en')).toBe(true)
    expect(root.scrollTop).toBe(94)
    expect(showsBookEnd(root, 'en')).toBe(true)

    root.querySelector('[data-text]')!.prepend(image)
    expect(bookEndView(root, 'en')).toBe('past')
    expect(placeBookEnd(root, 'en')).toBe(true)
    expect(root.scrollTop).toBe(0)
    expect(showsBookEnd(root, 'en')).toBe(true)
  })
})

/** A window the phone layout's condition holds for, which jsdom has no `matchMedia` to say. */
function inThePhoneLayout() {
  vi.stubGlobal('matchMedia', () => ({ matches: false }))
}

/** Where each text node's first character falls in the book. */
let bases = new WeakMap<Node, number>()

/**
 * A text of `blocks`, each its words and, where given, an aside set after the
 * first `[n, text]` characters; `paged` lays it in pages, else in lines.
 * `vertical` stands the lines up, 30 px wide, running leftward from the
 * right edge, or paged, a page 400 px high each down the screen.
 * `verticalPageCapacity` can change as vertical pages reflow. A
 * `{ figure: n }` is a figure between blocks, `n` lines tall from the start
 * of a line (paged, `n` pages), naming no block; `{ after: k }` is one set
 * on after the words before it, `k` characters' room long.
 */
function text(
  paged: boolean,
  blocks: (
    | string
    | [string, number, string]
    | { figure: number }
    | { after: number }
  )[],
  vertical = false,
  verticalPageCapacity = () => PER,
) {
  bases = new WeakMap()
  const el = document.createElement('div')
  if (paged) el.dataset.paged = ''
  if (vertical) el.dataset.vertical = ''
  const flow = flowIn(el)
  let at = 0
  const box = (g: number) => {
    const per = vertical && paged ? verticalPageCapacity() : PER
    const line = Math.floor(g / per)
    if (vertical) {
      const x = paged ? PAGE - WIDE : PAGE - (line + 1) * WIDE - el.scrollLeft
      const height = paged ? TALL / per : 20
      const y = (paged ? line * TALL : 0) + (g % per) * height - el.scrollTop
      return new DOMRect(x, y, WIDE, height)
    }
    const x = paged
      ? line * PAGE + (g % PER) * WIDE - el.scrollLeft
      : (g % PER) * WIDE
    const y = paged ? 0 : line * 20 - el.scrollTop
    return new DOMRect(x, y, WIDE, 20)
  }
  /** The box from character slot `start` to `end`, as `getBoundingClientRect` gives a box over several lines. */
  const spanning = (start: number, end: number) => () => {
    const [a, b] = [box(start), box(end)]
    return new DOMRect(a.left, a.top, b.right - a.left, b.bottom - a.top)
  }
  let block = 0
  for (const given of blocks) {
    if (!Array.isArray(given) && typeof given === 'object') {
      const start = 'after' in given ? at : Math.ceil(at / PER) * PER
      const end = start + ('after' in given ? given.after : given.figure * PER)
      const figure = document.createElement('figure')
      figure.dataset.figure = ''
      figure.getBoundingClientRect = spanning(start, end - 1)
      flow.append(figure)
      at = end
      continue
    }
    const [words, cut, aside] =
      typeof given === 'string' ? [given, given.length, undefined] : given
    const p = document.createElement('p')
    p.dataset.block = String(block++)
    const own = document.createElement('span')
    own.dataset.text = ''
    const first = document.createTextNode(words.slice(0, cut))
    bases.set(first, at)
    own.append(first)
    if (aside !== undefined) {
      const peek = document.createElement('span')
      peek.dataset.aside = ''
      peek.append(aside)
      const rest = document.createTextNode(words.slice(cut))
      bases.set(rest, at + cut)
      own.append(peek, rest)
    }
    p.append(own)
    const start = at
    p.getBoundingClientRect = spanning(start, at + words.length - 1)
    p.getClientRects = () => [box(start)] as unknown as DOMRectList
    flow.append(p)
    at += words.length
  }
  el.getBoundingClientRect = () => new DOMRect(0, 0, PAGE, TALL)
  Object.defineProperty(el, 'clientWidth', { value: PAGE })
  Object.defineProperty(el, 'clientHeight', { value: TALL })
  el.scrollTo = ((to: ScrollToOptions) => {
    if (to.left !== undefined) el.scrollLeft = to.left
    if (to.top !== undefined) el.scrollTop = to.top
  }) as typeof el.scrollTo
  Range.prototype.getClientRects = function (this: Range) {
    // A range over an item's contents (`itemEnd`'s) has no boxes here: the
    // items carry their own, so an item ends where its last box does.
    if (this.startContainer.nodeType !== Node.TEXT_NODE) {
      return [] as unknown as DOMRectList
    }
    const base = bases.get(this.startContainer) ?? 0
    return [box(base + this.startOffset)] as unknown as DOMRectList
  }
  document.body.append(el)
  return el
}

/** Forty characters, a page's worth and more, then a short block. */
const LONG = 'a'.repeat(45)

/** A character's width in a compared column, twenty of which fill half a page. */
const NARROW = PAGE / 2 / PER

/**
 * A compared row: each column's blocks as `[block, characters]`. It starts on
 * the page after the last row's, or on page `on`, sharing the page that row
 * ends on.
 */
interface Row {
  left: [number, number][]
  right: [number, number][]
  on?: number
}

/**
 * Two editions compared and paged, each row named from its first left block.
 * A column runs on over the row's pages twenty characters to a page, the left
 * one down the page's left half and the right one down its right half, so a
 * page can hold the words of one column and none of the other.
 */
function compared(rows: Row[]) {
  const el = document.createElement('div')
  el.dataset.paged = ''
  el.dataset.compared = ''
  const flow = flowIn(el)
  const spots = new WeakMap<Node, (offset: number) => DOMRect>()
  let next = 0
  for (const { left, right, on = next } of rows) {
    const row = document.createElement('div')
    row.dataset.block = String(left[0][0])
    const column = (side: string, blocks: [number, number][], lane: number) => {
      const cell = document.createElement('div')
      let slot = 0
      for (const [block, length] of blocks) {
        const words = document.createElement('p')
        words.dataset.pick = `${side}:${block}`
        const node = document.createTextNode('a'.repeat(length))
        const base = slot
        spots.set(node, (offset) => {
          const at = base + offset
          const page = on + Math.floor(at / PER)
          const x = page * PAGE + lane + (at % PER) * NARROW
          return new DOMRect(x - el.scrollLeft, 0, NARROW, 20)
        })
        words.append(node)
        cell.append(words)
        slot += length
      }
      row.append(cell)
      return slot
    }
    const read = column('left', left, 0)
    const other = column('right', right, PAGE / 2)
    const pages = Math.ceil(Math.max(read, other) / PER)
    row.getBoundingClientRect = () =>
      new DOMRect(on * PAGE - el.scrollLeft, 0, pages * PAGE, TALL)
    flow.append(row)
    next = on + pages
  }
  el.getBoundingClientRect = () => new DOMRect(0, 0, PAGE, TALL)
  Object.defineProperty(el, 'clientWidth', { value: PAGE })
  el.scrollTo = ((to: ScrollToOptions) => {
    el.scrollLeft = to.left ?? el.scrollLeft
  }) as typeof el.scrollTo
  Range.prototype.getClientRects = function (this: Range) {
    const spot = spots.get(this.startContainer) as (at: number) => DOMRect
    return [spot(this.startOffset)] as unknown as DOMRectList
  }
  document.body.append(el)
  return el
}

/** One row of both columns over three pages. */
const THREE_PAGES: Row[] = [{ left: [[0, 45]], right: [[0, 45]] }]

/** A row whose left column ends on its first page and whose right runs onto a second. */
const LEFT_ENDS_FIRST: Row = { left: [[0, 10]], right: [[0, 30]] }

describe('a place finer than a block', () => {
  it('is the first character on the page, inside the block the page starts in', () => {
    const el = text(true, ['short', LONG])
    el.scrollLeft = PAGE
    expect(topOf(el)).toEqual({ block: 1, at: 15 })
    el.scrollLeft = 2 * PAGE
    expect(topOf(el)).toEqual({ block: 1, at: 35 })
  })

  it('is on the page only while its character is, by more than a pixel', () => {
    const el = text(true, ['short', LONG])
    el.scrollLeft = PAGE
    expect(shows(el, { block: 1, at: 15 })).toBe(true)
    expect(shows(el, { block: 1, at: 14 })).toBe(false)
    expect(shows(el, { block: 1, at: 35 })).toBe(false)
  })

  it('is kept while shown, and is the top of the page once it is not', () => {
    const el = text(true, ['short', LONG])
    el.scrollLeft = PAGE
    const anchor = { block: 1, at: 20 }
    expect(kept(el, anchor)).toBe(anchor)
    el.scrollLeft = 2 * PAGE
    expect(kept(el, anchor)).toEqual({ block: 1, at: 35 })
  })

  it('turns to the page holding its character, and without one to the block’s first line', () => {
    const el = text(true, ['short', LONG])
    show(el, 1, 30)
    expect(el.scrollLeft).toBe(PAGE)
    show(el, 1, 40)
    expect(el.scrollLeft).toBe(2 * PAGE)
    show(el, 1)
    expect(el.scrollLeft).toBe(0)
  })

  it('scrolled, is the first character on the screen, and scrolls its line to the top', () => {
    const el = text(false, ['short', LONG])
    el.scrollTop = 20
    expect(topOf(el)).toEqual({ block: 1, at: 15 })
    expect(shows(el, { block: 1, at: 15 })).toBe(true)
    show(el, 1, 40)
    expect(el.scrollTop).toBe(40)
  })

  it('counts a block’s own words past a peek set among them', () => {
    const el = text(true, [
      'short',
      [LONG, 10, 'a peek of thirty letters, long'],
    ])
    const words = el.querySelector('[data-block="1"] [data-text]') as Element
    expect(wordNodes(words).map((n) => n.length)).toEqual([10, 35])
    el.scrollLeft = PAGE
    expect(topOf(el)).toEqual({ block: 1, at: 15 })
  })

  it('is the block alone where nothing can be measured', () => {
    const el = text(true, ['short', LONG])
    Range.prototype.getClientRects =
      undefined as unknown as Range['getClientRects']
    el.scrollLeft = PAGE
    expect(topOf(el)).toEqual({ block: 1, at: 0 })
    expect(shows(el, { block: 1, at: 15 })).toBe(false)
  })
})

describe('a place in vertical text', () => {
  it('scrolled, is the first character in from the right edge, scrollLeft run negative', () => {
    const el = text(false, ['short', LONG], true)
    el.scrollLeft = -WIDE
    expect(topOf(el)).toEqual({ block: 1, at: 15 })
    expect(shows(el, { block: 1, at: 15 })).toBe(true)
    expect(shows(el, { block: 1, at: 14 })).toBe(false)
    show(el, 1, 40)
    expect(el.scrollLeft).toBe(-2 * WIDE)
  })

  it('paged, is the first character on the page down the screen', () => {
    const el = text(true, ['short', LONG], true)
    el.scrollTop = TALL
    expect(topOf(el)).toEqual({ block: 1, at: 15 })
    expect(shows(el, { block: 1, at: 14 })).toBe(false)
    show(el, 1, 40)
    expect(el.scrollTop).toBe(2 * TALL)
    show(el, 1)
    expect(el.scrollTop).toBe(0)
  })
})

describe('a vertical Slide landing after reflow', () => {
  it.each([
    { state: 'still active', nativeEnd: true, canceled: false, landing: 400 },
    { state: 'canceled', nativeEnd: true, canceled: true, landing: 800 },
    {
      state: 'expired without scrollend',
      nativeEnd: false,
      canceled: false,
      landing: 800,
    },
  ])(
    'lands a delayed repeat from the right page when the first Slide is $state',
    ({ nativeEnd, canceled, landing }) => {
      const clock = vi.spyOn(performance, 'now').mockReturnValue(100)
      onTestFinished(() => clock.mockRestore())
      let perPage = PER
      const el = text(true, ['short', 'a'.repeat(75)], true, () => perPage)
      Object.defineProperty(el, 'scrollHeight', { value: 4 * TALL })
      if (!nativeEnd) {
        const prototype = HTMLElement.prototype
        const descriptor = Object.getOwnPropertyDescriptor(
          prototype,
          'onscrollend',
        )
        if (descriptor) {
          Reflect.deleteProperty(prototype, 'onscrollend')
          onTestFinished(() => {
            Object.defineProperty(prototype, 'onscrollend', descriptor)
          })
        }
      }
      expect('onscrollend' in el).toBe(nativeEnd)
      let smoothTop: number | undefined
      el.scrollTo = (({ top, behavior }: ScrollToOptions) => {
        if (behavior === 'smooth') smoothTop = top
        else if (top !== undefined) el.scrollTop = top
      }) as typeof el.scrollTo

      turn(el, 1, 'slide')
      expect(smoothTop).toBe(400)
      el.scrollTop = 393
      expect(takeSlideLanding(el)).toBeUndefined()
      if (canceled) cancelTurn(el)

      // The first destination (block 1, character 15) fits on page one now.
      perPage = 25
      clock.mockReturnValue(636)
      smoothTop = undefined
      turn(el, 1, 'slide')
      if (smoothTop !== undefined) {
        el.scrollTop = smoothTop
        takeSlideLanding(el)
      }
      expect(el.scrollTop).toBe(landing)
    },
  )

  it.each([
    { capacity: 10, corrected: true, passage: 'moves to a later page' },
    { capacity: 18, corrected: false, passage: 'stays on the requested page' },
  ])(
    'shows the intended passage when it $passage',
    ({ capacity, corrected }) => {
      const leading = 'short'
      let perPage = PER
      const el = text(true, [leading, LONG], true, () => perPage)
      Object.defineProperty(el, 'scrollHeight', {
        get: () => Math.ceil((leading.length + LONG.length) / perPage) * TALL,
      })
      let smoothTop = 0
      el.scrollTo = (({ top, behavior }: ScrollToOptions) => {
        if (top === undefined) return
        if (behavior === 'smooth') smoothTop = top
        else el.scrollTop = top
      }) as typeof el.scrollTo

      // Slot 20 starts page two before reflow: five characters plus fifteen.
      const passage = { block: 1, at: 15 }
      turn(el, 1, 'slide')
      perPage = capacity
      expect(takeSlideLanding(el)).toBeUndefined()

      el.scrollTop = smoothTop
      const landing = takeSlideLanding(el)
      expect(shows(el, passage)).toBe(true)
      expect(landing?.corrected).toBe(corrected)
    },
  )
})

describe('a place in a compared row, paged', () => {
  it('placed whole, forgets the character read as it forgets the fraction', () => {
    const anchor = { block: 3, at: 0, into: 0.5, read: { block: 3, at: 40 } }
    expect(whole(anchor)).toEqual({ block: 3, at: 0 })
  })

  it('placed whole, forgets a character read taken with no fraction', () => {
    const anchor = { block: 3, at: 0, read: { block: 3, at: 40 } }
    expect(whole(anchor)).toEqual({ block: 3, at: 0 })
  })

  it('goes back to the page it was taken on, whatever its fraction rounds to', () => {
    // A row from 32 px, 1521.75 px long over two 1000 px pages: taken at the
    // second page's start, its fraction times its length falls a hair short.
    const el = document.createElement('div')
    el.dataset.paged = ''
    el.dataset.compared = ''
    const row = document.createElement('div')
    row.dataset.block = '0'
    row.getBoundingClientRect = () =>
      new DOMRect(32 - el.scrollLeft, 0, 1521.75, TALL)
    flowIn(el).append(row)
    el.getBoundingClientRect = () => new DOMRect(0, 0, 1000, TALL)
    Object.defineProperty(el, 'clientWidth', { value: 1000 })
    el.scrollTo = ((to: ScrollToOptions) => {
      el.scrollLeft = to.left ?? el.scrollLeft
    }) as typeof el.scrollTo
    document.body.append(el)
    el.scrollLeft = 1000
    const anchor = anchorOf(el)
    expect(anchor.into).toBeGreaterThan(0)
    el.scrollLeft = 0
    show(el, anchor.block, anchor.at, anchor)
    expect(el.scrollLeft).toBe(1000)
  })

  it('turns to the page holding the character read, whatever the fraction would name', () => {
    const el = compared(THREE_PAGES)
    el.scrollLeft = 2 * PAGE
    show(el, 0, 0, { into: 0.1, read: { block: 0, at: 25 } })
    expect(el.scrollLeft).toBe(PAGE)
    show(el, 0, 0, { into: 0.1, read: { block: 0, at: 44 } })
    expect(el.scrollLeft).toBe(2 * PAGE)
  })

  it('goes by the fraction where the character read is no longer drawn', () => {
    const el = compared(THREE_PAGES)
    show(el, 0, 0, { into: 0.5, read: { block: 7, at: 0 } })
    expect(el.scrollLeft).toBe(PAGE)
  })
})

describe('the character read on a page a compared row carries over onto', () => {
  it('is the first of the column read on that page', () => {
    const el = compared(THREE_PAGES)
    el.scrollLeft = PAGE
    expect(anchorOf(el)).toEqual({
      block: 0,
      at: 0,
      into: 1 / 3,
      read: { block: 0, at: 20 },
    })
    el.scrollLeft = 2 * PAGE
    expect(anchorOf(el)).toEqual({
      block: 0,
      at: 0,
      into: 2 / 3,
      read: { block: 0, at: 40 },
    })
  })

  it('is named in the block the page reads in, past a block that ended on an earlier page', () => {
    const el = compared([
      {
        left: [
          [0, 10],
          [1, 35],
        ],
        right: [[0, 45]],
      },
    ])
    el.scrollLeft = PAGE
    expect(anchorOf(el).read).toEqual({ block: 1, at: 10 })
  })

  it('is in the next row where the column read ended before this page and that row starts on it', () => {
    const el = compared([
      LEFT_ENDS_FIRST,
      { left: [[1, 5]], right: [[1, 5]], on: 1 },
    ])
    el.scrollLeft = PAGE
    expect(anchorOf(el)).toEqual({
      block: 0,
      at: 0,
      into: 0.5,
      read: { block: 1, at: 0 },
    })
  })

  it('is the row’s first on the page the row starts on', () => {
    const el = compared(THREE_PAGES)
    expect(anchorOf(el)).toEqual({
      block: 0,
      at: 0,
      into: 0,
      read: { block: 0, at: 0 },
    })
  })

  it('in the phone layout is taken on the page the row starts on too', () => {
    inThePhoneLayout()
    expect(anchorOf(compared(THREE_PAGES)).read).toEqual({ block: 0, at: 0 })
  })

  it('is none on a page holding only the other column’s words', () => {
    const el = compared([LEFT_ENDS_FIRST])
    el.scrollLeft = PAGE
    expect(anchorOf(el)).toEqual({ block: 0, at: 0, into: 0.5 })
  })

  it('is none where the next row’s words start on a later page', () => {
    const el = compared([LEFT_ENDS_FIRST, { left: [[1, 5]], right: [[1, 5]] }])
    el.scrollLeft = PAGE
    expect(anchorOf(el)).toEqual({ block: 0, at: 0, into: 0.5 })
  })
})

describe('the character kept after a placing, compared and paged', () => {
  it('is the one placed while that is on the page', () => {
    const el = compared(THREE_PAGES)
    el.scrollLeft = PAGE
    expect(readPlaced(el, { block: 0, at: 25 })).toEqual({ block: 0, at: 25 })
  })

  it('is the page’s first of the column read once the one placed is off it', () => {
    const el = compared(THREE_PAGES)
    el.scrollLeft = PAGE
    expect(readPlaced(el, { block: 0, at: 0 })).toEqual({ block: 0, at: 20 })
  })

  it('is none where the page holds only the other column’s words', () => {
    const el = compared([LEFT_ENDS_FIRST])
    el.scrollLeft = PAGE
    expect(readPlaced(el, { block: 0, at: 0 })).toBeUndefined()
  })

  it('is the one placed in the phone layout too', () => {
    inThePhoneLayout()
    expect(readPlaced(compared(THREE_PAGES), { block: 0, at: 5 })).toEqual({
      block: 0,
      at: 5,
    })
  })

  it('is none scrolled, outside compare, or with no text', () => {
    const scrolled = compared(THREE_PAGES)
    delete scrolled.dataset.paged
    expect(readPlaced(scrolled, { block: 0, at: 0 })).toBeUndefined()
    const single = text(true, ['short', LONG])
    expect(readPlaced(single, { block: 0, at: 0 })).toBeUndefined()
    expect(readPlaced(null, { block: 0, at: 0 })).toBeUndefined()
  })
})

describe('whether a re-place goes by the character read', () => {
  it('holds compared and paged in the sidebar layout', () => {
    expect(keepsRead(compared(THREE_PAGES))).toBe(true)
  })

  it('holds in the phone layout too', () => {
    inThePhoneLayout()
    expect(keepsRead(compared(THREE_PAGES))).toBe(true)
  })

  it('does not hold scrolled, outside compare, or with no text', () => {
    const scrolled = compared(THREE_PAGES)
    delete scrolled.dataset.paged
    expect(keepsRead(scrolled)).toBe(false)
    expect(keepsRead(text(true, ['short', LONG]))).toBe(false)
    expect(keepsRead(null)).toBe(false)
  })
})

describe('the block saved for the page showing', () => {
  /** Block 0 over pages 0 to 2, blocks 1 and 2 opening on page 2, block 3 on page 3. */
  const BLOCKS = [LONG, 'b'.repeat(5), 'c'.repeat(20), 'd'.repeat(5)]

  it('is the first block to open on the page, past one carried onto it', () => {
    const el = text(true, BLOCKS)
    el.scrollLeft = PAGE * 2
    expect(topOf(el).block, 'the block carried over').toBe(0)
    expect(resumeBlock(el)).toBe(1)
  })

  it('is the block carried onto a page none opens on', () => {
    const el = text(true, BLOCKS)
    el.scrollLeft = PAGE
    expect(resumeBlock(el)).toBe(0)
  })

  it('is the block carried onto the book’s last page', () => {
    const el = text(true, [LONG])
    el.scrollLeft = PAGE * 2
    expect(resumeBlock(el)).toBe(0)
  })

  it('passes over a figure at the top of the page', () => {
    const el = text(true, ['a'.repeat(20), { figure: 1 }, 'b'.repeat(5)])
    el.scrollLeft = PAGE
    expect(resumeBlock(el)).toBe(1)
  })

  it('goes by the pages running down, vertical', () => {
    const el = text(true, BLOCKS, true)
    el.scrollTop = TALL * 2
    expect(resumeBlock(el)).toBe(1)
    el.scrollTop = TALL
    expect(resumeBlock(el)).toBe(0)
  })

  it('is the top block scrolled, where a screen’s length on a block opens', () => {
    const el = text(false, ['a'.repeat(500), 'b'.repeat(20)])
    el.scrollTop = TALL + 20
    expect(topOf(el).block).toBe(0)
    expect(resumeBlock(el)).toBe(0)
  })

  it('is block 0 with no text', () => {
    expect(resumeBlock(null)).toBe(0)
  })

  describe('compared', () => {
    /** Blocks 4 to 6 of the column read in one row: pages 0, 1 and 3 are where they open. */
    const MERGED: Row[] = [
      {
        left: [
          [4, 30],
          [5, 30],
          [6, 30],
        ],
        right: [[4, 90]],
      },
    ]

    it('is the block opening on the page, inside the row', () => {
      const el = compared(MERGED)
      el.scrollLeft = PAGE * 3
      expect(topOf(el).block, 'the block the row is named from').toBe(4)
      expect(resumeBlock(el)).toBe(6)
    })

    it('is the first of the blocks opening on the page', () => {
      const el = compared([
        {
          left: [
            [0, 25],
            [1, 5],
            [2, 5],
          ],
          right: [[0, 35]],
        },
      ])
      el.scrollLeft = PAGE
      expect(resumeBlock(el)).toBe(1)
    })

    it('is the block carried onto a page none opens on, not the row’s first', () => {
      const el = compared(MERGED)
      el.scrollLeft = PAGE * 2
      expect(resumeBlock(el)).toBe(5)
    })

    it('is the row’s block where the page holds only the other column’s words', () => {
      const el = compared([
        { left: [[3, 10]], right: [[3, 30]] },
        { left: [[4, 10]], right: [[4, 10]] },
      ])
      el.scrollLeft = PAGE
      expect(resumeBlock(el)).toBe(3)
    })

    it('is the last block of the column read to open before a page of the row holding none of it', () => {
      const el = compared([
        {
          left: [
            [4, 30],
            [5, 10],
          ],
          right: [[4, 90]],
        },
      ])
      el.scrollLeft = PAGE * 3
      expect(topOf(el).block, 'the block the row is named from').toBe(4)
      expect(resumeBlock(el)).toBe(5)
    })
  })
})

it('resumes a carried last block at its own slot before and at the ending', () => {
  const el = text(true, ['a'.repeat(10), 'b'.repeat(45)])
  el.scrollLeft = PAGE
  expect(resumeBlock(el)).toBe(1)
  el.scrollLeft = 2 * PAGE
  expect(resumeBlock(el)).toBe(1)
})

describe('a match on the page', () => {
  it('in a single column is on it while its own character is', () => {
    const el = text(true, ['short', LONG])
    el.scrollLeft = PAGE
    expect(matchShows(el, { block: 1, start: 15 })).toBe(true)
    expect(matchShows(el, { block: 1, start: 14 })).toBe(false)
    expect(matchShows(el, { block: 1, start: 35 })).toBe(false)
  })

  it('compared is on it while the column read holds that character there', () => {
    const el = compared(THREE_PAGES)
    el.scrollLeft = PAGE
    expect(matchShows(el, { block: 0, start: 20 })).toBe(true)
    expect(matchShows(el, { block: 0, start: 39 })).toBe(true)
    expect(matchShows(el, { block: 0, start: 19 })).toBe(false)
    expect(matchShows(el, { block: 0, start: 40 })).toBe(false)
  })

  it('compared is looked for in the row holding its block', () => {
    const el = compared([
      { left: [[0, 25]], right: [[0, 25]] },
      { left: [[1, 10]], right: [[1, 10]] },
    ])
    el.scrollLeft = 2 * PAGE
    expect(matchShows(el, { block: 1, start: 2 })).toBe(true)
    el.scrollLeft = PAGE
    expect(matchShows(el, { block: 1, start: 2 })).toBe(false)
  })

  it('compared is not on it where only another column draws its block', () => {
    const el = compared([{ left: [[0, 45]], right: [[9, 45]] }])
    expect(matchShows(el, { block: 9, start: 0 })).toBe(false)
  })
})

describe('the character the reader is at, stepping through matches', () => {
  it('outside a compared text is the anchor’s own, with a character read on the page', () => {
    const el = text(true, ['short', LONG])
    el.scrollLeft = PAGE
    const anchor = { block: 1, at: 15, read: { block: 1, at: 20 } }
    expect(readingAt(el, anchor)).toBe(anchor)
  })

  it('compared is the character read while that is on the screen, ahead of the anchor’s own', () => {
    const el = compared(THREE_PAGES)
    el.scrollLeft = PAGE
    const anchor = { block: 0, at: 21, read: { block: 0, at: 30 } }
    expect(readingAt(el, anchor)).toBe(anchor.read)
  })

  it('compared is the anchor’s own once the character read is off the screen', () => {
    const el = compared(THREE_PAGES)
    el.scrollLeft = PAGE
    const anchor = { block: 0, at: 21, read: { block: 0, at: 5 } }
    expect(readingAt(el, anchor)).toBe(anchor)
  })

  it('compared is the first of the column read on the screen once both are off it', () => {
    const el = compared(THREE_PAGES)
    el.scrollLeft = 2 * PAGE
    const anchor = { block: 0, at: 0, read: { block: 0, at: 25 } }
    expect(readingAt(el, anchor)).toEqual({ block: 0, at: 40 })
  })

  it('compared is the anchor’s own where the screen holds none of the column read', () => {
    const el = compared([LEFT_ENDS_FIRST])
    el.scrollLeft = PAGE
    const anchor = { block: 0, at: 3 }
    expect(readingAt(el, anchor)).toBe(anchor)
  })
})

describe('an image loading in a compared text, paged', () => {
  /** Three one-page rows, blocks 0 to 2, with an image in row `at`. */
  const withImage = (at: number) => {
    const el = compared(
      [0, 1, 2].map((block) => ({
        left: [[block, 5]],
        right: [[block, 5]],
      })) as Row[],
    )
    const image = document.createElement('img')
    el.querySelector(`[data-block="${at}"]`)?.append(image)
    return { el, image }
  }

  it('moves what is read up to the row of the character read, later than the anchor’s own', () => {
    const anchor = { block: 0, at: 0, read: { block: 2, at: 3 } }
    const between = withImage(1)
    expect(movesAnchor(between.el, anchor, between.image)).toBe(true)
    const inside = withImage(2)
    expect(movesAnchor(inside.el, anchor, inside.image)).toBe(true)
  })

  it('does not move what is read from a row after the character read', () => {
    const anchor = { block: 0, at: 0, read: { block: 1, at: 3 } }
    const after = withImage(2)
    expect(movesAnchor(after.el, anchor, after.image)).toBe(false)
  })

  it('with no character read goes by the anchor’s own row', () => {
    const anchor = { block: 1, at: 0 }
    const before = withImage(0)
    expect(movesAnchor(before.el, anchor, before.image)).toBe(true)
    const after = withImage(2)
    expect(movesAnchor(after.el, anchor, after.image)).toBe(false)
  })
})

describe('the child holding a block, among thousands', () => {
  /** A paged text of `children`, each a block's number or `null` for a figure, which names none. */
  const laid = (children: (number | null)[]) => {
    const el = document.createElement('div')
    el.dataset.paged = ''
    const flow = flowIn(el)
    for (const block of children) {
      if (block === null) {
        const f = document.createElement('figure')
        f.dataset.figure = ''
        f.append(document.createElement('img'))
        flow.append(f)
      } else {
        const p = document.createElement('p')
        p.dataset.block = String(block)
        flow.append(p)
      }
    }
    return el
  }
  /** The children of `el`'s one flow, in order. */
  const itemsOf = (el: HTMLElement) =>
    [...(el.firstElementChild as HTMLElement).children] as HTMLElement[]
  /** The image of the figure `el` ends on. */
  const lastImage = (el: HTMLElement) =>
    itemsOf(el).at(-1)?.firstElementChild as Element
  /** A paged text of `count` blocks, a figure before every seventh and one after the last. */
  const long = (count: number) =>
    laid([
      ...Array.from({ length: count }, (_, block) =>
        block % 7 === 0 ? [null, block] : [block],
      ).flat(),
      null,
    ])
  /** `count` figures in a row. */
  const figures = (count: number) => Array<null>(count).fill(null)
  /** The image of the figure set before block `block`. */
  const imageBefore = (el: HTMLElement, block: number) =>
    el.querySelector(`[data-block="${block}"]`)?.previousElementSibling
      ?.firstElementChild as Element
  /** Counts the `data-block`s read until the test ends. */
  const counted = () => {
    const read = vi.spyOn(HTMLElement.prototype, 'dataset', 'get')
    onTestFinished(() => read.mockRestore())
    return () => read.mock.calls.length
  }

  it('is the block itself, past the figures before it and before those after it', () => {
    const el = long(300)
    for (const block of [0, 7, 70, 140, 294]) {
      const image = imageBefore(el, block)
      expect(movesAnchor(el, { block, at: 0 }, image)).toBe(true)
      expect(movesAnchor(el, { block: block - 1, at: 0 }, image)).toBe(
        block === 0,
      )
    }
    const last = lastImage(el)
    expect(movesAnchor(el, { block: 299, at: 0 }, last)).toBe(false)
  })

  it.each([
    ['figures between blocks', long(60)],
    [
      'long runs of figures before and after',
      laid([...figures(40), 0, 1, 2, ...figures(40)]),
    ],
    [
      'runs of figures between blocks',
      laid([0, ...figures(9), 1, 2, ...figures(30), 3, null]),
    ],
    ['figures alone', laid(figures(5))],
    ['blocks alone', laid([0, 1, 2])],
    // Compared, a row whose read column is empty names the block the row
    // after it names; the figures here are only how the test tells the last
    // such child from an earlier one.
    [
      'children naming one block, figures between them',
      laid([0, 1, null, 1, null, 1, 2]),
    ],
  ])(
    'is the last child to start at or before the block, as reading every child finds it, with %s',
    (_, el) => {
      const children = itemsOf(el)
      const images = [...el.querySelectorAll('img')]
      const named = children.filter((c) => c.dataset.block !== undefined)
      for (let block = -1; block <= named.length; block++) {
        const held = children.findLast((c) => Number(c.dataset.block) <= block)
        for (const image of images) {
          expect(movesAnchor(el, { block, at: 0 }, image)).toBe(
            !held ||
              (held.compareDocumentPosition(image) &
                Node.DOCUMENT_POSITION_PRECEDING) !==
                0,
          )
        }
      }
    },
  )

  it('is found reading a few of the children, not all of them', () => {
    const el = long(3000)
    const image = imageBefore(el, 1400)
    const reads = counted()
    expect(movesAnchor(el, { block: 1400, at: 0 }, image)).toBe(true)
    expect(reads()).toBeLessThan(100)
  })

  it('reads a long run of figures after the block once, not at every halving', () => {
    const el = laid([...figures(400), 0, 1, 2, ...figures(400)])
    const last = lastImage(el)
    const reads = counted()
    expect(movesAnchor(el, { block: 2, at: 0 }, last)).toBe(false)
    expect(reads()).toBeLessThan(itemsOf(el).length)
  })
})

describe('a place at a figure', () => {
  it('scrolled, is the figure the screen starts in, named from the block after it, and how far into it', () => {
    // Block 0 on line 0, the figure on lines 1 to 3, block 1 from line 4.
    const el = text(false, ['short', { figure: 3 }, LONG])
    el.scrollTop = 35
    const anchor = anchorOf(el)
    expect(anchor).toEqual({ block: 1, at: 0, figure: -1, into: 0.25 })
    expect(shows(el, anchor)).toBe(true)
    el.scrollTop = 200
    expect(shows(el, anchor)).toBe(false)
    expect(kept(el, anchor)).not.toEqual(anchor)
    show(el, anchor.block, anchor.at, anchor)
    expect(el.scrollTop).toBe(35)
  })

  it('paged, is a figure a page starts with, and turns to its page rather than to the words after it', () => {
    // Block 0 on page 0, the figure filling page 1, block 1 from page 2.
    const el = text(true, ['short', { figure: 1 }, LONG])
    el.scrollLeft = PAGE
    const anchor = anchorOf(el)
    expect(anchor).toEqual({ block: 1, at: 0, figure: -1 })
    expect(kept(el, anchor)).toBe(anchor)
    show(el, 0)
    show(el, anchor.block, anchor.at, anchor)
    expect(el.scrollLeft).toBe(PAGE)
    show(el, anchor.block)
    expect(el.scrollLeft).toBe(2 * PAGE)
  })

  it('is named from the block before it where a figure ends the book', () => {
    // Blocks 0 and 1 on lines 0 to 2, the figure on lines 3 to 5.
    const el = text(false, ['short', LONG, { figure: 3 }])
    el.scrollTop = 70
    const anchor = anchorOf(el)
    expect(anchor).toMatchObject({ block: 1, at: 0, figure: 1 })
    expect(anchor.into).toBeCloseTo(1 / 6)
    el.scrollTop = 0
    show(el, anchor.block, anchor.at, anchor)
    expect(el.scrollTop).toBeCloseTo(70)
  })

  it('is placed by its block where no figure is drawn where it names, or no child is its block’s own', () => {
    const el = text(true, ['short', { figure: 1 }, LONG])
    // Two children back from block 1 is block 0, not a figure.
    const words = { block: 1, at: 0, figure: -2 }
    expect(shows(el, words)).toBe(false)
    show(el, words.block, words.at, words)
    expect(el.scrollLeft).toBe(2 * PAGE)
    // No child is block 2's, so the figure before block 1 is not its.
    const none = { block: 2, at: 0, figure: -1 }
    expect(shows(el, none)).toBe(false)
    show(el, none.block, none.at, none)
    expect(el.scrollLeft).toBe(2 * PAGE)
  })
})

describe('a word brought into sight', () => {
  /** How long the text runs along its reading axis. */
  const LENGTH = 5000
  const START = 1000

  /** A screen `start` pixels into the text, along its reading axis. */
  function screenOf({ paged = false, vertical = false } = {}, start = START) {
    const el = document.createElement('div')
    if (paged) el.dataset.paged = ''
    if (vertical) el.dataset.vertical = ''
    el.getBoundingClientRect = () => new DOMRect(0, 0, PAGE, TALL)
    Object.defineProperties(el, {
      clientWidth: { value: PAGE },
      clientHeight: { value: TALL },
      scrollWidth: { value: LENGTH },
      scrollHeight: { value: LENGTH },
    })
    el.scrollTo = ((to: ScrollToOptions) => {
      if (to.left !== undefined) el.scrollLeft = to.left
      if (to.top !== undefined) el.scrollTop = to.top
    }) as typeof el.scrollTo
    el.scrollBy = ((by: ScrollToOptions) => {
      el.scrollLeft += by.left ?? 0
      el.scrollTop += by.top ?? 0
    }) as typeof el.scrollBy
    if (vertical && !paged) el.scrollLeft = 0 - start
    else if (paged && !vertical) el.scrollLeft = start
    else el.scrollTop = start
    return el
  }

  const wordOf = (...boxes: DOMRect[]) =>
    ({ getClientRects: () => boxes }) as unknown as Range
  /** A word's box, `top` down the screen and `left` across it. */
  const wordAt = (top: number, left = 100) => new DOMRect(left, top, 60, 20)
  /** A cover across the whole screen, from `top` down to `bottom`. */
  const band = (top: number, bottom: number) =>
    new DOMRect(0, top, PAGE, bottom - top)
  /** A cover down the whole screen, from `left` across to `right`. */
  const strip = (left: number, right: number) =>
    new DOMRect(left, 0, right - left, TALL)

  describe('scrolled', () => {
    it('scrolls on by the least that shows a word past the end of the screen', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(500)), [])
      expect(el.scrollTop).toBe(START + 120)
    })

    it('scrolls back by the least that shows a word before the screen', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(-50)), [])
      expect(el.scrollTop).toBe(START - 50)
    })

    it('lands on a whole pixel with all of the word showing, going on', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(500.5)), [])
      expect(el.scrollTop).toBe(START + 121)
    })

    it('lands on a whole pixel with all of the word showing, going back', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(-50.5)), [])
      expect(el.scrollTop).toBe(START - 51)
    })

    it('shows the last line of a word running on past the screen', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(390), wordAt(410)), [])
      expect(el.scrollTop).toBe(START + 30)
    })

    it('shows the first line of a word running back before the screen', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(-40), wordAt(-20)), [])
      expect(el.scrollTop).toBe(START - 40)
    })

    it('leaves a word in sight where it is', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(100)), [])
      expect(el.scrollTop).toBe(START)
    })

    it.each([-0.4, 380.4])(
      'counts a word at %f, a hair over the edge, as in sight',
      (top) => {
        const el = screenOf()
        bringIntoSight(el, wordOf(wordAt(top)), [])
        expect(el.scrollTop).toBe(START)
      },
    )

    it('clears a cover the word lies under', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(350)), [band(300, TALL)])
      expect(el.scrollTop).toBe(START + 70)
    })

    it('takes the shorter way back past a cover in the middle', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(230)), [band(150, 250)])
      expect(el.scrollTop).toBe(START - 20)
    })

    it('takes the shorter way on past a cover in the middle', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(150)), [band(150, 250)])
      expect(el.scrollTop).toBe(START + 20)
    })

    it('takes the longer way where the book does not reach back the shorter', () => {
      const el = screenOf({}, 0)
      bringIntoSight(el, wordOf(wordAt(230)), [band(150, 250)])
      expect(el.scrollTop).toBe(100)
    })

    it('passes over a cover to one side of the word', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(500)), [strip(300, PAGE)])
      expect(el.scrollTop).toBe(START + 120)
    })

    it('stays where a cover hides the whole screen', () => {
      const el = screenOf()
      bringIntoSight(el, wordOf(wordAt(100)), [band(0, TALL)])
      expect(el.scrollTop).toBe(START)
    })

    it('stays where the word is longer than the room a cover leaves', () => {
      const el = screenOf()
      const word = new DOMRect(100, 100, 60, 60)
      bringIntoSight(el, wordOf(word), [band(50, TALL)])
      expect(el.scrollTop).toBe(START)
    })

    it('stays at the start of the book where only going back would clear a cover', () => {
      const el = screenOf({}, 0)
      bringIntoSight(el, wordOf(wordAt(50)), [band(0, 100)])
      expect(el.scrollTop).toBe(0)
    })

    it('stays at the end of the book where only going on would clear a cover', () => {
      const end = LENGTH - TALL
      const el = screenOf({}, end)
      bringIntoSight(el, wordOf(wordAt(350)), [band(300, TALL)])
      expect(el.scrollTop).toBe(end)
    })

    it('stays for a cover level with one piece of a word and across from the other', () => {
      const el = screenOf()
      const word = wordOf(wordAt(100, 500), wordAt(120, 0))
      bringIntoSight(el, word, [new DOMRect(0, 90, 200, 25)])
      expect(el.scrollTop).toBe(START)
    })

    it('moves for a cover over one piece of a word on two lines', () => {
      const el = screenOf()
      const word = wordOf(wordAt(100, 500), wordAt(120, 0))
      bringIntoSight(el, word, [new DOMRect(0, 110, 200, 40)])
      expect(el.scrollTop).toBe(START + 30)
    })
  })

  describe('scrolled, in vertical text', () => {
    const vertical = { vertical: true }
    const columnAt = (left: number, top = 100) => new DOMRect(left, top, 30, 60)

    it('scrolls on, leftward, to a column past the left of the screen', () => {
      const el = screenOf(vertical)
      bringIntoSight(el, wordOf(columnAt(-100)), [])
      expect(el.scrollLeft).toBe(-START - 100)
    })

    it('scrolls back, rightward, to a column past the right of the screen', () => {
      const el = screenOf(vertical)
      bringIntoSight(el, wordOf(columnAt(650)), [])
      expect(el.scrollLeft).toBe(-START + 80)
    })

    it('clears a cover narrower than the text', () => {
      const el = screenOf(vertical)
      const cover = new DOMRect(0, 300, 200, 100)
      bringIntoSight(el, wordOf(columnAt(100, 320)), [cover])
      expect(el.scrollLeft).toBe(-START - 100)
    })

    it('passes over a cover above the word’s own lines', () => {
      const el = screenOf(vertical)
      bringIntoSight(el, wordOf(columnAt(-100, 200)), [band(0, 100)])
      expect(el.scrollLeft).toBe(-START - 100)
    })

    it('stays where a cover lies as wide as the text', () => {
      const el = screenOf(vertical)
      bringIntoSight(el, wordOf(columnAt(100, 320)), [band(300, TALL)])
      expect(el.scrollLeft).toBe(-START)
    })

    it('stays at the start of the book where only going back would clear a cover', () => {
      const el = screenOf(vertical, 0)
      const cover = new DOMRect(400, 300, 200, 100)
      bringIntoSight(el, wordOf(columnAt(500, 320)), [cover])
      expect(el.scrollLeft).toBe(0)
    })
  })

  describe('paged', () => {
    const paged = { paged: true }
    const ON_PAGE_TWO = 2 * PAGE

    it('turns on to the page a word starts on', () => {
      const el = screenOf(paged, ON_PAGE_TWO)
      bringIntoSight(el, wordOf(wordAt(100, 700)), [])
      expect(el.scrollLeft).toBe(3 * PAGE)
    })

    it('turns back to the page a word starts on', () => {
      const el = screenOf(paged, ON_PAGE_TWO)
      bringIntoSight(el, wordOf(wordAt(100, -700)), [])
      expect(el.scrollLeft).toBe(0)
    })

    it('stays on the page a word is on', () => {
      const el = screenOf(paged, ON_PAGE_TWO)
      bringIntoSight(el, wordOf(wordAt(100, 100)), [])
      expect(el.scrollLeft).toBe(ON_PAGE_TWO)
    })

    it('goes by the first piece of a word broken over a turn', () => {
      const el = screenOf(paged, ON_PAGE_TWO)
      bringIntoSight(el, wordOf(wordAt(100, 500), wordAt(0, 700)), [])
      expect(el.scrollLeft).toBe(ON_PAGE_TWO)
    })

    it('stays on the word’s page whatever is drawn over it', () => {
      const el = screenOf(paged, ON_PAGE_TWO)
      bringIntoSight(el, wordOf(wordAt(100, 100)), [strip(0, 200)])
      expect(el.scrollLeft).toBe(ON_PAGE_TWO)
    })

    it('moves nothing for a word with no boxes', () => {
      const el = screenOf(paged, ON_PAGE_TWO)
      bringIntoSight(el, wordOf(), [])
      expect(el.scrollLeft).toBe(ON_PAGE_TWO)
    })

    it('turns down the screen in vertical text', () => {
      const el = screenOf({ paged: true, vertical: true }, 2 * TALL)
      bringIntoSight(el, wordOf(wordAt(500)), [])
      expect(el.scrollTop).toBe(3 * TALL)
    })

    it('turns back up the screen in vertical text', () => {
      const el = screenOf({ paged: true, vertical: true }, 2 * TALL)
      bringIntoSight(el, wordOf(wordAt(-100)), [])
      expect(el.scrollTop).toBe(TALL)
    })
  })
})

describe('the chapter’s pages, on a page a figure fills', () => {
  const block = (words: string, heading = false) => ({
    text: words,
    heading,
    sentences: [[0, words.length]] as [number, number][],
  })
  /** `text`, paged and `pages` pages wide. */
  const paged = (blocks: Parameters<typeof text>[1], pages: number) => {
    const el = text(true, blocks)
    Object.defineProperty(el, 'scrollWidth', { value: pages * PAGE })
    return el
  }

  it('counts a page of figures alone before a chapter’s heading as that chapter’s first page, and leaves the page of text before it the chapter before’s', () => {
    // Page 0: chapter one. Page 1: a figure. Page 2: chapter two.
    const blocks = [
      block('ONE', true),
      block('abc'),
      block('TWO', true),
      block('def'),
    ]
    const el = paged(['ONE', 'abc', { figure: 1 }, 'TWO', 'def'], 3)
    const chapter = () => pagesOf(el, contents(blocks), topBlock(el))?.chapter
    expect(chapter()).toEqual({ at: 1, of: 1 })
    el.scrollLeft = PAGE
    expect(chapter()).toEqual({ at: 1, of: 2 })
    el.scrollLeft = 2 * PAGE
    expect(chapter()).toEqual({ at: 2, of: 2 })
  })

  it('counts a cover before the book’s first heading as its first chapter’s first page', () => {
    const blocks = [block('ONE', true), block('abc')]
    const el = paged([{ figure: 1 }, 'ONE', 'abc'], 2)
    expect(pagesOf(el, contents(blocks), topBlock(el))).toEqual({
      at: 1,
      of: 2,
      chapter: { at: 1, of: 2 },
    })
  })

  it('counts a cover and a frontispiece before the book’s first heading as its first chapter’s first two pages', () => {
    const blocks = [block('ONE', true), block('abc')]
    const el = paged([{ figure: 1 }, { figure: 1 }, 'ONE', 'abc'], 3)
    const chapter = () => pagesOf(el, contents(blocks), topBlock(el))?.chapter
    expect(chapter()).toEqual({ at: 1, of: 3 })
    el.scrollLeft = PAGE
    expect(chapter()).toEqual({ at: 2, of: 3 })
    el.scrollLeft = 2 * PAGE
    expect(chapter()).toEqual({ at: 3, of: 3 })
  })

  it('leaves a figure that ends a chapter on the page holding its last words that chapter’s, and the next chapter’s heading its first page', () => {
    // Page 0: chapter one, and a figure after its words to the page's end.
    // Page 1: chapter two.
    const blocks = [
      block('ONE', true),
      block('abc'),
      block('TWO', true),
      block('def'),
    ]
    const el = paged(['ONE', 'abc', { after: 14 }, 'TWO', 'def'], 2)
    const chapter = () => pagesOf(el, contents(blocks), topBlock(el))?.chapter
    expect(chapter()).toEqual({ at: 1, of: 1 })
    el.scrollLeft = PAGE
    expect(chapter()).toEqual({ at: 1, of: 1 })
  })

  it('counts a chapter from the page after the one the text before its figures ends on, not the one it starts on, where that text runs over two pages', () => {
    // Page 0: chapter one and the start of its paragraph. Page 1: the
    // paragraph's end and a figure set after it. Page 2: a figure. Page 3:
    // chapter two.
    const words = 'a'.repeat(30)
    const blocks = [
      block('ONE', true),
      block(words),
      block('TWO', true),
      block('def'),
    ]
    const el = paged(
      ['ONE', words, { after: 5 }, { figure: 1 }, 'TWO', 'def'],
      4,
    )
    const chapter = () => pagesOf(el, contents(blocks), topBlock(el))?.chapter
    expect(chapter()).toEqual({ at: 1, of: 2 })
    el.scrollLeft = PAGE
    expect(chapter()).toEqual({ at: 2, of: 2 })
    el.scrollLeft = 2 * PAGE
    expect(chapter()).toEqual({ at: 1, of: 2 })
    el.scrollLeft = 3 * PAGE
    expect(chapter()).toEqual({ at: 2, of: 2 })
  })

  it('counts two pages of figures alone before a chapter’s heading as its first two pages, and the heading’s page as its third', () => {
    // Page 0: chapter one. Pages 1 and 2: a figure each. Page 3: chapter two.
    const blocks = [
      block('ONE', true),
      block('abc'),
      block('TWO', true),
      block('def'),
    ]
    const el = paged(
      ['ONE', 'abc', { figure: 1 }, { figure: 1 }, 'TWO', 'def'],
      4,
    )
    const chapter = () => pagesOf(el, contents(blocks), topBlock(el))?.chapter
    expect(chapter()).toEqual({ at: 1, of: 1 })
    el.scrollLeft = PAGE
    expect(chapter()).toEqual({ at: 1, of: 3 })
    el.scrollLeft = 2 * PAGE
    expect(chapter()).toEqual({ at: 2, of: 3 })
    el.scrollLeft = 3 * PAGE
    expect(chapter()).toEqual({ at: 3, of: 3 })
  })

  it('counts a chapter from its heading’s page where the chapter before ends on that page, a figure between', () => {
    // Page 0: chapter one, a figure and chapter two's heading. Pages 1 and 2:
    // the rest of chapter two.
    const blocks = [
      block('ONE', true),
      block('abc'),
      block('TWO', true),
      block('d'.repeat(30)),
    ]
    const el = paged(['ONE', 'abc', { after: 5 }, 'TWO', 'd'.repeat(30)], 3)
    const chapter = () => pagesOf(el, contents(blocks), topBlock(el))?.chapter
    expect(chapter()).toEqual({ at: 1, of: 1 })
    el.scrollLeft = PAGE
    expect(chapter()).toEqual({ at: 2, of: 3 })
    el.scrollLeft = 2 * PAGE
    expect(chapter()).toEqual({ at: 3, of: 3 })
  })
})
