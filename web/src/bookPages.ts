/**
 * Where a book's text is, measured off the laid-out page: the block at the
 * top, the page a block is on, and the turn of a page. Scrolled, the blocks
 * run down one column; paged (`data-paged`), they run on in screen-high
 * columns, scrolled sideways a screen at a time: a page each, or on a spread
 * (`data-spread`) two side by side. Vertical (`data-vertical`), the blocks
 * run leftward from the right edge, and paged, the pages run down, or two
 * side by side run leftward.
 */
import { type Entry, entryAt } from './book'
import type { PageTransition } from './modules/bookLayout'
import { paintedBox, pointInSlot } from './notes'

/** Duration of the fade page turn transition, matching iOS's 160 ms ease-out. */
const FADE_TURN_MS = 160
/** Tracking window when there is no native landing or scrollend to clear it. */
const SLIDE_SETTLE_MS = 500
const slidingTo = new WeakMap<
  HTMLElement,
  {
    target: number
    at: number
    canMove: boolean
    previous: number
    destination?: Anchor
  }
>()
/** Where along its reading axis a paged text's last turn takes it: `turning`. */
const turningTo = new WeakMap<HTMLElement, number>()
const fadeTurns = new WeakMap<HTMLElement, Animation[]>()

function cancelFade(text: HTMLElement) {
  for (const prev of fadeTurns.get(text) ?? []) prev.cancel()
  fadeTurns.delete(text)
}

/** Cancel any in-flight page turn transition (smooth slide tracking or fade animation). */
export function cancelTurn(text: HTMLElement | null) {
  if (!text) return
  slidingTo.delete(text)
  cancelFade(text)
}

function fadeFlows(text: HTMLElement) {
  cancelFade(text)
  const active: Animation[] = []
  for (const box of flowsIn(text)) {
    if (typeof box.animate !== 'function') continue
    active.push(
      box.animate([{ opacity: 0 }, { opacity: 1 }], {
        duration: FADE_TURN_MS,
        easing: 'ease-out',
      }),
    )
  }
  fadeTurns.set(text, active)
}

/**
 * How `text` is laid out: set vertically or not, paged or scrolled, and
 * paged, as two pages side by side (`data-spread`) or one.
 */
export interface Flow {
  vertical: boolean
  paged: boolean
  spread: boolean
}

export function flowOf(text: HTMLElement): Flow {
  return {
    vertical: text.dataset.vertical !== undefined,
    paged: text.dataset.paged !== undefined,
    spread: text.dataset.spread !== undefined,
  }
}

/**
 * Whether this browser can set vertical text as two pages: WebKit by laying
 * its columns along the horizontal axis, Chromium by wrapping a column into
 * rows of a set height, which needs both properties. Asked of the engine and
 * never of the user agent; with neither, vertical text keeps its one page.
 */
export function canSpreadVertically(): boolean {
  if (typeof CSS === 'undefined' || typeof CSS.supports !== 'function') {
    return false
  }
  return (
    CSS.supports('-webkit-column-axis', 'horizontal') ||
    (CSS.supports('column-wrap', 'wrap') &&
      CSS.supports('column-height', '1px'))
  )
}

/**
 * Whether the reading axis is sideways, leftward or rightward: scrolled
 * vertical text runs on leftward, and horizontal pages are turned sideways.
 * Vertical pages run down, as a scrolled horizontal text does, but two side
 * by side are turned leftward, as a printed book's are.
 */
const sideways = (flow: Flow) =>
  flow.vertical !== flow.paged || (flow.vertical && flow.spread)

/**
 * Where `rect` starts and ends along the reading axis, in pixels that grow as
 * reading goes on. Vertical text read sideways, scrolled or two pages side
 * by side, reads leftward, so its edges are turned about: a box's right edge
 * is its start.
 */
function blockStart(flow: Flow, rect: DOMRect): number {
  if (!sideways(flow)) return rect.top
  return flow.vertical ? -rect.right : rect.left
}

function blockEnd(flow: Flow, rect: DOMRect): number {
  if (!sideways(flow)) return rect.bottom
  return flow.vertical ? -rect.left : rect.right
}

/**
 * How far `text` is scrolled along its reading axis, never below 0: vertical
 * text read sideways has a `scrollLeft` that runs from 0 negative.
 */
function progress(text: HTMLElement, flow = flowOf(text)): number {
  if (!sideways(flow)) return text.scrollTop
  return flow.vertical ? Math.max(0, -text.scrollLeft) : text.scrollLeft
}

function setProgress(
  text: HTMLElement,
  to: number,
  flow = flowOf(text),
  turned = false,
) {
  slidingTo.delete(text)
  cancelFade(text)
  if (turned) turningTo.set(text, to)
  else turningTo.delete(text)
  if (!sideways(flow)) text.scrollTo({ top: to })
  else text.scrollTo({ left: flow.vertical ? -to : to })
}

/** Scroll `text` on `by` pixels along its reading axis, or back where `by` is negative. */
export function addProgress(
  text: HTMLElement,
  by: number,
  flow = flowOf(text),
) {
  if (!sideways(flow)) text.scrollBy({ top: by })
  else text.scrollBy({ left: flow.vertical ? -by : by })
}

/** A screen of `text` along its reading axis: paged, a page, or a spread of two. */
function pageSize(text: HTMLElement, flow = flowOf(text)): number {
  return sideways(flow) ? text.clientWidth : text.clientHeight
}

/**
 * One page of `text` along its reading axis: half a spread, whose gutter is
 * its two side paddings as one page's column gap is, or else the screen.
 */
function pitchOf(text: HTMLElement, flow = flowOf(text)): number {
  const size = pageSize(text, flow)
  return flow.spread ? size / 2 : size
}

/**
 * The empty pages a spread opens with: one before a cover, which sits alone
 * on the first spread's front side (`data-cover`'s `::before` in
 * `book.css`), and none otherwise.
 */
function blankBefore(text: HTMLElement): 0 | 1 {
  return flowOf(text).spread && text.dataset.cover !== undefined ? 1 : 0
}

/**
 * The page showing, from 0 at the pitch (`pitchOf`), the blank before a
 * cover counted: on a spread its first page, or its second where the first
 * is that blank.
 */
function pageShown(text: HTMLElement, flow = flowOf(text)): number {
  const screen = Math.round(progress(text, flow) / pageSize(text, flow))
  return flow.spread ? Math.max(2 * screen, blankBefore(text)) : screen
}

/**
 * How many pages `text` has. On a spread, up to the page its last item
 * ends on, less the empty page before a cover: the room `::after` leaves at
 * the end, so the last spread can be scrolled to, is not a page.
 */
function pageCount(text: HTMLElement, flow = flowOf(text)): number {
  if (!flow.spread) {
    return Math.max(1, Math.round(extent(text, flow) / pageSize(text, flow)))
  }
  const last = lastItem(text)
  return (
    pageHolding(text, last, 'last', pitchOf(text, flow)) + 1 - blankBefore(text)
  )
}

/** All of `text` along its reading axis, the length its pages divide. */
function extent(text: HTMLElement, flow = flowOf(text)): number {
  return sideways(flow) ? text.scrollWidth : text.scrollHeight
}

/** Whether `rect` reaches past the start of `text`'s screen, by more than a pixel. */
function pastStart(text: HTMLElement, flow: Flow, ahead = 0) {
  const past = endPastStart(text, flow, ahead)
  return (rect: DOMRect) => past(blockEnd(flow, rect))
}

/** Whether an end along the reading axis lies past the start of `text`'s screen, by more than a pixel. */
function endPastStart(text: HTMLElement, flow: Flow, ahead = 0) {
  const start = blockStart(flow, text.getBoundingClientRect()) + ahead
  return (end: number) => end > start + 1
}

/**
 * The flows `text` is drawn in, its `.book-flow` children, in order: a book
 * is cut into flows (`bookFlows.ts`) so that no one box runs on past what a
 * browser will paint.
 */
export function flowsIn(text: HTMLElement): HTMLElement[] {
  return [...text.children].filter(
    (child): child is HTMLElement =>
      child instanceof HTMLElement && child.classList.contains('book-flow'),
  )
}

/**
 * The items of `text` in reading order, every flow's children: blocks, or
 * compared rows, and the figures between them.
 */
export function itemsIn(text: HTMLElement): Element[] {
  return flowsIn(text).flatMap((flow) => [...flow.children])
}

/** The flow `item` is drawn in, where the text is drawn in flows. */
function flowHolding(item: Element): Element | undefined {
  const parent = item.parentElement
  return parent?.classList.contains('book-flow') ? parent : undefined
}

/** The item after `item`: its next sibling, or at its flow's end the next flow's first. */
export function itemAfter(item: Element): Element | undefined {
  if (item.nextElementSibling) return item.nextElementSibling
  for (
    let flow = flowHolding(item)?.nextElementSibling;
    flow?.classList.contains('book-flow');
    flow = flow.nextElementSibling
  ) {
    if (flow.firstElementChild) return flow.firstElementChild
  }
  return undefined
}

/** The item before `item`: its previous sibling, or at its flow's start the previous flow's last. */
export function itemBefore(item: Element): Element | undefined {
  if (item.previousElementSibling) return item.previousElementSibling
  for (
    let flow = flowHolding(item)?.previousElementSibling;
    flow?.classList.contains('book-flow');
    flow = flow.previousElementSibling
  ) {
    if (flow.lastElementChild) return flow.lastElementChild
  }
  return undefined
}

function firstItem(text: HTMLElement): Element | undefined {
  return (
    flowsIn(text).find((flow) => flow.firstElementChild)?.firstElementChild ??
    undefined
  )
}

function lastItem(text: HTMLElement): Element | undefined {
  return (
    flowsIn(text).findLast((flow) => flow.lastElementChild)?.lastElementChild ??
    undefined
  )
}

/**
 * Where `item` ends along the reading axis: at the end of the last of its own
 * boxes that what it holds reaches, its words, pictures and inner boxes. A
 * box past them holds nothing: paged, WebKit sets a block inside an inline
 * box (a translation among a paragraph's words, `Interlinear` in
 * `BookReader.tsx`) without the room a page's end leaves before the line
 * carried over it, while the paragraph's own box keeps that room, so its last
 * box can run on onto a page nothing in it reaches. None where it has no box.
 */
function itemEnd(flow: Flow, item: Element): number | undefined {
  if (item.getClientRects().length === 0) return undefined
  // Its boxes run on in reading order, so their bounding box ends where the
  // last of them does.
  const own = blockEnd(flow, item.getBoundingClientRect())
  const range = document.createRange()
  // jsdom lays nothing out, and has no boxes for a range.
  if (typeof range.getClientRects !== 'function') return own
  range.selectNodeContents(item)
  let reached = Number.NEGATIVE_INFINITY
  for (const rect of range.getClientRects()) {
    if (rect.width > 0 && rect.height > 0) {
      reached = Math.max(reached, blockEnd(flow, rect))
    }
  }
  // Words that run on past the box's side are not on a page further on.
  return reached === Number.NEGATIVE_INFINITY ? own : Math.min(own, reached)
}

/** `itemEnd`, or where `item` draws no box, the end of its bounding box. */
function endOf(flow: Flow, item: Element): number {
  return itemEnd(flow, item) ?? blockEnd(flow, item.getBoundingClientRect())
}

/** The end of a flow `sizeFlows` sets its margin on. */
type FlowEnd = 'marginInlineEnd' | 'marginBlockEnd'

/**
 * The end margin `sizeFlows` last gave each flow, as it worked it out, and
 * the end it is on: the style's own value can come back rounded when read,
 * so a check against it would find a change on every call.
 */
const flowMargins = new WeakMap<Element, { end: FlowEnd; px: number }>()

/**
 * Paged, give each flow (a box a page in size whose columns run on past it,
 * `book.css`) an end margin that takes it to the end of the last page its
 * items reach (`itemEnd`), and that page count as `data-pages`, so the next
 * flow starts on a page of its own, a whole number of pages (`pitchOf`) from
 * the text's start: on two pages, a spread's second after a flow that ends on
 * its first. The margin is the pages less the box's own length, so a box
 * longer than a page still ends on a page's end. Measures every flow before
 * writing any, writes only what changed, and returns whether anything did.
 */
export function sizeFlows(text: HTMLElement): boolean {
  const flow = flowOf(text)
  if (!flow.paged) return false
  const pitch = pitchOf(text, flow)
  if (pitch <= 0) return false
  // Two vertical pages lay the flows out leftward, along their block axis;
  // every other paged layout along their inline axis.
  const side: FlowEnd =
    flow.spread && flow.vertical ? 'marginBlockEnd' : 'marginInlineEnd'
  const sized = flowsIn(text).map((box) => {
    const rect = box.getBoundingClientRect()
    const start = blockStart(flow, rect)
    const item = box.lastElementChild
    const end = (item && itemEnd(flow, item)) ?? start
    const pages = Math.max(1, Math.floor((end - 1 - start) / pitch) + 1)
    const margin = pages * pitch - (blockEnd(flow, rect) - start)
    return { box, pages: String(pages), margin }
  })
  let changed = false
  for (const { box, pages, margin } of sized) {
    // Within a layout unit is no change: a box's edges can be read a
    // rounding apart from one call to the next.
    const was = flowMargins.get(box)
    if (was?.end !== side || !(Math.abs(was.px - margin) < 0.01)) {
      // A margin an earlier layout left on the other end would stand out
      // across the paging axis, past the text's edge.
      if (was && was.end !== side) box.style[was.end] = ''
      box.style[side] = `${margin}px`
      flowMargins.set(box, { end: side, px: margin })
      changed = true
    }
    if (box.dataset.pages !== pages) {
      box.dataset.pages = pages
      changed = true
    }
  }
  return changed
}

/**
 * The first of `count` things in order that `holds` holds for, or the last
 * where it holds for none, found by halving: it holds for every one after
 * one it holds for.
 */
function firstHolding(count: number, holds: (i: number) => boolean): number {
  let lo = 0
  let hi = count - 1
  while (lo < hi) {
    const mid = (lo + hi) >> 1
    if (holds(mid)) hi = mid
    else lo = mid + 1
  }
  return lo
}

/**
 * The item of `text` the screen starts in: the first whose end along the
 * reading axis is past the screen's start. Found by halving, since the items
 * run in order: first the flow, by its last item, as a flow can draw no box
 * of its own, then the item in it.
 */
export function topChild(
  text: HTMLElement,
  ahead = 0,
): HTMLElement | undefined {
  const flow = flowOf(text)
  const past = endPastStart(text, flow, ahead)
  // An item's box decides where it ends before the screen's start or starts
  // past it, since where what it holds ends (`itemEnd`) lies inside the box.
  // Only an item across the start is judged by `itemEnd`, as a flow's last
  // box can run on, empty, onto the next flow's first page: that takes a
  // range over the item's words, too dear for every step of the halving.
  const reaches = (item: Element) => {
    const box = item.getBoundingClientRect()
    if (!past(blockEnd(flow, box))) return false
    if (past(blockStart(flow, box))) return true
    return past(endOf(flow, item))
  }
  const flows = flowsIn(text).filter((box) => box.lastElementChild)
  const found = flows[
    firstHolding(flows.length, (i) =>
      reaches(flows[i].lastElementChild as Element),
    )
  ] as HTMLElement | undefined
  const items = found?.children
  if (!items) return undefined
  return items[firstHolding(items.length, (i) => reaches(items[i]))] as
    | HTMLElement
    | undefined
}

/**
 * The first block not yet scrolled past. Compared, the column's children are
 * rows, each naming the first of its left edition's blocks. A figure between
 * blocks names none and is passed over: one at the top of the screen leaves
 * the block after it the top, which `anchorOf` names the figure from, or
 * where it closes a flow holding blocks, the block before it (`nearBlock`).
 */
export function topBlock(text: HTMLElement | null): number {
  return blockFrom(text ? topChild(text) : undefined)
}

function blockFrom(child: HTMLElement | undefined): number {
  // Stepped from the child found rather than searched among blocks alone,
  // which would take gathering them all on every scroll. Back, where the
  // figures that end the book are all that is left on screen.
  const found = child && (nearBlock(child, 'next') ?? nearBlock(child, 'back'))
  return Number(found?.dataset.block ?? 0)
}

/**
 * The block to save for the page showing, the one a book opened there comes
 * back to this page by. A book opens on the page a block's first line is on,
 * compared its first words in the column read, so paged that is the first
 * block to open on this page: `topBlock` can be one carried over from a page
 * before, and saved it would open a page back. A page no block opens on is
 * named by the block carried onto it, which compared can be inside a row, past
 * the first block the row is named from.
 */
export function resumeBlock(text: HTMLElement | null): number {
  const top = topBlock(text)
  const first = text && topChild(text)
  if (!text || !first || !flowOf(text).paged) return top
  const flow = flowOf(text)
  // On a spread, the page read is its first, as `pageShown` counts it: a
  // block opening on the second is past it, and saved, a book opened at it
  // with one page would open a page on.
  const size = pitchOf(text, flow)
  const page = pageShown(text, flow)
  const carried = keepsRead(text) ? readOnPage(text, flow, first)?.block : top
  // A page of a row holding only a figure or the other column's words is named
  // by the last block of the column read to open before it in that row: the
  // row's first can lie many pages further back. Where none has yet, it is the
  // block the row is named from, since a block of an earlier row would reopen
  // before this row begins.
  //
  // The walk keeps to `first`'s flow: a flow is paged as a box of its own,
  // so no page holds two flows' lines.
  let opened = top
  for (
    let child: Element | null = first;
    child;
    child = child.nextElementSibling
  ) {
    for (const { block, rect } of openingsIn(text, child)) {
      const on = Math.floor(along(text, flow, blockStart(flow, rect)) / size)
      if (on === page) return block
      if (on > page) return carried ?? opened
      opened = block
    }
  }
  return carried ?? opened
}

type BookEnd =
  | { kind: 'text'; node: Text; at: number }
  | { kind: 'image'; image: HTMLImageElement | null; holder: Element }

/**
 * Skip trailing whitespace and default-ignorable Unicode code points,
 * counting a supplementary control as two UTF-16 units. The offset still
 * addresses the original shaped text, where a range measures its glyph.
 */
function lastContentOffset(text: string): number {
  for (let end = text.length; end > 0; ) {
    const ignored = text
      .slice(Math.max(0, end - 2), end)
      .match(/(?:\s|\p{Default_Ignorable_Code_Point})$/u)
    if (!ignored) return end - 1
    end -= ignored[0].length
  }
  return -1
}

/** The last piece of the edition's own content in reading order. */
function bookEnd(root: HTMLElement, active: string): BookEnd | undefined {
  const compared = root.dataset.compared !== undefined
  if (
    !compared &&
    root.dataset.edition !== undefined &&
    root.dataset.edition !== active
  ) {
    return undefined
  }
  for (let row = lastItem(root); row; row = itemBefore(row)) {
    const cell = compared
      ? [...row.children].find(
          (child) => child.getAttribute('data-column') === active,
        )
      : undefined
    for (
      let block = compared ? cell?.lastElementChild : row;
      block;
      block = compared ? block.previousElementSibling : null
    ) {
      if (block.hasAttribute('data-figure')) {
        return {
          kind: 'image',
          image: block.querySelector('img'),
          holder: block,
        }
      }
      const words = compared
        ? block.hasAttribute('data-pick') && block
        : block.querySelector(':scope > [data-text]')
      if (!words) continue
      const node = wordNodes(words).findLast(
        (node) => lastContentOffset(node.data) >= 0,
      )
      const image = [
        ...words.querySelectorAll<HTMLImageElement>('img.book-inline-image'),
      ].findLast((image) => !image.closest('[data-aside]'))
      if (
        image &&
        (!node ||
          node.compareDocumentPosition(image) &
            Node.DOCUMENT_POSITION_FOLLOWING)
      ) {
        return { kind: 'image', image, holder: image }
      }
      if (node) {
        return { kind: 'text', node, at: lastContentOffset(node.data) }
      }
    }
  }
  return undefined
}

/** The actual art, excluding the empty room around a page image set to contain. */
function endArtwork(
  image: HTMLImageElement | null,
  allowHidden = false,
): DOMRect | undefined {
  if (!image?.complete || !image.naturalWidth || !image.naturalHeight)
    return undefined
  const style = getComputedStyle(image)
  if (!allowHidden && style.visibility !== 'visible') return undefined
  const box = image.getBoundingClientRect()
  if (style.objectFit !== 'contain') return box
  const art = paintedBox(
    { w: image.naturalWidth, h: image.naturalHeight },
    { w: box.width, h: box.height },
  )
  return new DOMRect(box.left + art.x, box.top + art.y, art.w, art.h)
}

function endBox(end: BookEnd, allowHidden = false): DOMRect | undefined {
  if (end.kind === 'image') return endArtwork(end.image, allowHidden)
  const parent = end.node.parentElement
  if (
    !parent ||
    (!allowHidden && getComputedStyle(parent).visibility !== 'visible')
  )
    return undefined
  return glyphRect(end.node, end.at)
}

/** The scrollport excludes the border and the space taken by scrollbars. */
function bookViewport(root: HTMLElement): DOMRect | undefined {
  if (!root.isConnected || root.clientWidth <= 0 || root.clientHeight <= 0)
    return undefined
  const box = root.getBoundingClientRect()
  return new DOMRect(
    box.left + root.clientLeft,
    box.top + root.clientTop,
    root.clientWidth,
    root.clientHeight,
  )
}

/** The endpoint must overlap the scrollport and its trailing edge must have come into view. */
export function showsBookEnd(root: HTMLElement, active: string): boolean {
  return bookEndView(root, active) === 'shown'
}

export function bookEndView(
  root: HTMLElement,
  active: string,
): 'shown' | 'covered' | 'pending' | 'unavailable' | 'away' | 'past' {
  const screen = bookViewport(root)
  const end = screen && bookEnd(root, active)
  if (!screen || !end) return 'unavailable'
  const flow = flowOf(root)
  if (
    end.kind === 'image' &&
    (!end.image?.complete || !end.image.naturalWidth)
  ) {
    const holder = end.holder.getClientRects()[0]
    if (
      holder &&
      holder.right >= screen.left &&
      holder.left < screen.right &&
      holder.bottom >= screen.top &&
      holder.top < screen.bottom
    ) {
      return end.image && !end.image.complete ? 'pending' : 'unavailable'
    }
    if (holder && blockEnd(flow, holder) <= blockStart(flow, screen))
      return 'past'
    return 'away'
  }
  const rect = endBox(end)
  if (!rect || rect.width <= 0 || rect.height <= 0) return 'unavailable'
  // A scroll can land on a whole pixel even when the end falls between two.
  if (blockEnd(flow, rect) > blockEnd(flow, screen) + 1) return 'away'
  if (blockEnd(flow, rect) <= blockStart(flow, screen)) return 'past'
  const left = Math.max(rect.left, screen.left)
  const right = Math.min(rect.right, screen.right)
  const top = Math.max(rect.top, screen.top)
  const bottom = Math.min(rect.bottom, screen.bottom)
  if (right <= left || bottom <= top) return 'unavailable'

  // The bars sit over the scrollport and can be present before they fade in.
  // A panel can sit beside the text instead, so only its overlap matters.
  const covers = root
    .closest('.book-reader')
    ?.querySelectorAll(
      '.reader-top-bar, .reader-bottom-bar, :scope[data-panel] .docked-panel',
    )
  for (const cover of covers ?? []) {
    const box = cover.getBoundingClientRect()
    if (
      Math.min(right, box.right) <= Math.max(left, box.left) ||
      Math.min(bottom, box.bottom) <= Math.max(top, box.top)
    )
      continue
    const style = getComputedStyle(cover)
    if (style.visibility === 'visible' && Number(style.opacity) > 0)
      return 'covered'
  }
  return 'shown'
}

/**
 * Place the screen holding the endpoint, using a figure's reserved box while
 * it loads. True means a placement was possible; the settled view must still
 * be measured to tell whether it shows the end. A staged scrollport is hidden
 * but still laid out: it can be placed without counting as a visible ending.
 */
export function placeBookEnd(
  root: HTMLElement,
  active: string,
  { allowHidden = false }: { allowHidden?: boolean } = {},
): boolean {
  const screen = bookViewport(root)
  const end = screen && bookEnd(root, active)
  if (!screen || !end) return false
  const drawn = endBox(end, allowHidden)
  // A lazy figure can have no height yet, but its laid-out wrapper still
  // gives us a position to scroll to so the browser can start the request.
  const rect =
    drawn ?? (end.kind === 'image' ? end.holder.getClientRects()[0] : undefined)
  if (!rect || (drawn && (drawn.width <= 0 || drawn.height <= 0))) return false
  const flow = flowOf(root)
  const edge = blockEnd(flow, rect)
  const size = pageSize(root, flow)
  const inside = edge - Math.min(HAIR, (edge - blockStart(flow, rect)) / 2)
  const to = flow.paged
    ? Math.floor(along(root, flow, inside) / size) * size
    : Math.ceil(progress(root, flow) + edge - blockEnd(flow, screen))
  setProgress(root, Math.max(0, to), flow)
  return true
}

/** The blocks that `child` of `text` opens, each with the box a book opened at it is placed by. */
function openingsIn(
  text: HTMLElement,
  child: Element,
): { block: number; rect: DOMRect }[] {
  if (keepsRead(text)) {
    const column = child.querySelectorAll<HTMLElement>(`[data-pick^="${READ}"]`)
    return [...column].flatMap((words) => {
      const rect = charRect(words, 0)
      const block = Number(words.dataset.pick?.slice(READ.length))
      return rect ? [{ block, rect }] : []
    })
  }
  if (!(child instanceof HTMLElement) || child.dataset.block === undefined) {
    return []
  }
  const rect = child.getClientRects()[0] ?? child.getBoundingClientRect()
  return [{ block: Number(child.dataset.block), rect }]
}

/**
 * `child` where it is a block, or the nearest block on from it, or back,
 * across flows. On out of a flow only where it holds figures alone, which go
 * with the block after them: a file of figures alone, as a cover or a
 * frontispiece is, or figures a budget cut sets apart from their file's
 * blocks (`beforeFigures` in `bookFlows.ts`), a file's closing ones too.
 * The figures that end a flow holding blocks are its chapter's closing
 * pictures, as a picture stays with the file it came from, so they find the
 * block before them instead.
 */
function nearBlock(child: HTMLElement, way: 'next' | 'back') {
  let at: Element | undefined = child
  while (at instanceof HTMLElement && at.dataset.block === undefined) {
    if (way === 'back') at = itemBefore(at)
    else if (at.nextElementSibling) at = at.nextElementSibling
    else at = figuresOnly(at.parentElement) ? itemAfter(at) : undefined
  }
  return at instanceof HTMLElement ? at : undefined
}

/**
 * A place in the text finer than a block: character `at` of block `block`'s
 * own words. A page often starts inside a paragraph, and a text laid out
 * again at another size or width keeps its reader on the page holding this
 * character rather than the one the paragraph starts on.
 */
export interface Anchor {
  block: number
  at: number
  /**
   * Where the screen starts in a figure rather than in words: the figure that
   * many items of the text (`itemsIn`) on from block `block`'s, or back where
   * it is negative, as the figures set before a block are. Placed by its block
   * alone, the reader would be taken past the figure to the words after it.
   */
  figure?: number
  /**
   * Scrolled, how far into its character, figure or compared row the screen
   * starts, or paged, how far into its compared row, a row being the one box
   * that runs on over pages: a fraction of that box's length along the reading
   * axis. Placed again, that point is the screen's start, so a line or figure
   * part scrolled past stays so. Against a box of another kind or size it
   * means nothing, so only a docked panel's set-in, the re-place after an
   * image loads and Back carry it, Back only while compared and paged, where
   * a `read` is placed before it at any size: the rest place it `whole`.
   */
  into?: number
  /**
   * Compared and paged: the character of the column read to keep on the page,
   * named in that column's own block, since `into` counts both columns and at
   * another width can name a page no longer holding what was read. The page's
   * first such character after a turn or a scroll, and after a placing the one
   * placed while it is on the page (`readPlaced`). None where the page holds
   * only another column's words, or at a search match. What carries `into`
   * carries this.
   */
  read?: { block: number; at: number }
}

/** The first character not yet scrolled past, found as `topBlock` finds its block. */
export function topOf(text: HTMLElement | null): Anchor {
  return topAt(text, text ? topChild(text) : undefined, 0)
}

function topAt(
  text: HTMLElement | null,
  child: HTMLElement | undefined,
  ahead: number,
): Anchor {
  const block = blockFrom(child)
  const words = text && wordsOf(text, block)
  if (!text || !words) return { block, at: 0 }
  return {
    block,
    at: firstPast(words, pastStart(text, flowOf(text), ahead)) ?? 0,
  }
}

/**
 * The first character of `words` that `past` holds for, found by halving, or
 * their last where it holds for none; none where a range cannot be measured.
 */
function firstPast(
  words: HTMLElement,
  past: (rect: DOMRect) => boolean,
): number | undefined {
  let lo = 0
  let hi = wordNodes(words).reduce((n, node) => n + node.length, 0) - 1
  while (lo < hi) {
    const mid = (lo + hi) >> 1
    const rect = charRect(words, mid)
    if (!rect) return undefined
    if (past(rect)) hi = mid
    else lo = mid + 1
  }
  return lo
}

/**
 * The reader's place as the screen now shows it: `topOf`'s character, or the
 * figure the screen starts in, which `topOf` passes over, and scrolled, how
 * far into either the screen starts. Paged, a page is placed whole, so that is
 * left out, except compared: a row's block alone would name the page the row
 * starts on, so the anchor holds how far into the row the page is and the
 * character read there (`Anchor.read`).
 */
export function anchorOf(text: HTMLElement | null): Anchor {
  return anchorAt(text, 0)
}

/** Measure the passage at a page offset without moving the scroll box. */
function anchorAt(text: HTMLElement | null, ahead: number): Anchor {
  const child = text ? topChild(text, ahead) : undefined
  const anchor =
    (text &&
      child?.dataset.figure !== undefined &&
      figureAnchor(text, child)) ||
    topAt(text, child, ahead)
  const flow = text && flowOf(text)
  if (!text || !flow) return anchor
  if (flow.paged && text.dataset.compared === undefined) return anchor
  const rect = boxOf(text, anchor)
  const length = rect ? blockEnd(flow, rect) - blockStart(flow, rect) : 0
  if (!rect || length <= 0) return anchor
  const start = blockStart(flow, text.getBoundingClientRect()) + ahead
  const into = (start - blockStart(flow, rect)) / length
  if (!flow.paged) return { ...anchor, into }
  const read = child ? readOnPage(text, flow, child, ahead) : undefined
  // A row that starts on this page starts below its padding, short of the
  // screen's start: not into it at all, or narrowed it would reach back a page.
  return { ...anchor, into: Math.max(0, into), ...(read && { read }) }
}

/**
 * Whether `text` is placed by the character read: compared and paged, where a
 * row's start can lie pages before the words being read.
 */
export function keepsRead(text: HTMLElement | null): boolean {
  return text?.dataset.compared !== undefined && flowOf(text).paged
}

/**
 * The character of the column read to keep after a placing at `place`: the
 * one placed while it is on the page, as a block's first words can be part
 * way down it, or else the page's first; none where `keepsRead` does not hold.
 */
export function readPlaced(
  text: HTMLElement | null,
  place: { block: number; at: number },
): Anchor['read'] {
  if (!text || !keepsRead(text)) return undefined
  if (matchShows(text, { block: place.block, start: place.at })) return place
  const child = topChild(text)
  return child && readOnPage(text, flowOf(text), child)
}

/**
 * The first character of the column read on the page showing, from row
 * `first` to its flow's end, as no page holds two flows' lines; none where
 * this page holds only other columns' words.
 */
function readOnPage(
  text: HTMLElement,
  flow: Flow,
  first: Element,
  ahead = 0,
): Anchor['read'] {
  const past = pastStart(text, flow, ahead)
  const end = blockEnd(flow, text.getBoundingClientRect()) + ahead
  for (let row: Element | null = first; row; row = row.nextElementSibling) {
    const column = row.querySelectorAll<HTMLElement>(`[data-pick^="${READ}"]`)
    for (const words of column) {
      const at = firstPast(words, past) ?? 0
      const rect = charRect(words, at)
      if (!rect || !past(rect)) continue
      if (blockStart(flow, rect) >= end - 1) return undefined
      return { block: Number(words.dataset.pick?.slice(READ.length)), at }
    }
  }
  return undefined
}

/**
 * `anchor` placed from its start: what the text goes back to once it is laid
 * out at another size or width, or in another layout, where `into` would be
 * a fraction of a box that is no longer the one it was measured against.
 */
export function whole(anchor: Anchor): Anchor {
  if (anchor.into === undefined && anchor.read === undefined) return anchor
  const { into: _, read: __, ...placed } = anchor
  return placed
}

/** `figure`, an item of `text`, named from the block `nearBlock` finds after it, or else before it, as at the book's end. */
function figureAnchor(
  text: HTMLElement,
  figure: HTMLElement,
): Anchor | undefined {
  const block = nearBlock(figure, 'next') ?? nearBlock(figure, 'back')
  if (!block) return undefined
  const items = itemsIn(text)
  return {
    block: Number(block.dataset.block),
    at: 0,
    figure: items.indexOf(figure) - items.indexOf(block),
  }
}

/** The figure `anchor` names, where it is still drawn beside its block. */
function figureOf(text: HTMLElement, anchor: Anchor): HTMLElement | undefined {
  const held = holding(text, anchor.block) as HTMLElement | undefined
  const own = held?.dataset.block === String(anchor.block)
  if (anchor.figure === undefined || !held || !own) return undefined
  const items = itemsIn(text)
  const figure = items[items.indexOf(held) + anchor.figure] as
    | HTMLElement
    | undefined
  return figure?.dataset.figure !== undefined ? figure : undefined
}

/**
 * The box `anchor` is placed by: its figure's, its character's, or where its
 * block's words are not drawn on their own, as in a compared row, the box of
 * the child holding it.
 */
function boxOf(text: HTMLElement, anchor: Anchor): DOMRect | undefined {
  if (anchor.figure !== undefined) {
    return figureOf(text, anchor)?.getBoundingClientRect()
  }
  const words = wordsOf(text, anchor.block)
  if (words) return charRect(words, anchor.at)
  return holding(text, anchor.block)?.getBoundingClientRect()
}

/** Whether `anchor`'s character or figure is on the page, or the screen, now showing. */
export function shows(text: HTMLElement | null, anchor: Anchor): boolean {
  return onScreen(text, anchor) === true
}

/**
 * Whether `anchor`'s character or figure is measured to be off the page or the
 * screen: not where it cannot be measured, as in a compared row.
 */
export function offScreen(text: HTMLElement | null, anchor: Anchor): boolean {
  return onScreen(text, anchor) === false
}

function onScreen(
  text: HTMLElement | null,
  anchor: Anchor,
): boolean | undefined {
  if (!text) return undefined
  const words = wordsOf(text, anchor.block)
  const rect =
    anchor.figure !== undefined
      ? figureOf(text, anchor)?.getBoundingClientRect()
      : words && charRect(words, anchor.at)
  if (!rect) return undefined
  return reachesScreen(text, rect)
}

/**
 * Whether a match's first character is on the page, or the screen, now
 * showing. Compared, a block's words are not drawn on their own, so it is
 * looked for in the column read, the one a search's matches are lit in.
 */
export function matchShows(
  text: HTMLElement | null,
  { block, start }: { block: number; start: number },
): boolean {
  if (!text) return false
  const words = wordsOf(text, block)
  const rect = words
    ? charRect(words, start)
    : readRect(text, { block, at: start })
  return rect !== undefined && reachesScreen(text, rect)
}

/**
 * The character the reader is at, for a step through a search's matches:
 * `anchor`'s, except compared. There it is the anchor's `read` while that is
 * on the screen, since a panel's narrower page can start on words already read.
 * Failing that, a compared anchor names a row's start, which in a row longer
 * than a screen lies behind the reader, so once that is off the screen too it
 * is the first character of the column read on the screen. Where the screen
 * holds none of that column's words, `anchor` is all there is.
 */
export function readingAt(
  text: HTMLElement | null,
  anchor: Anchor,
): { block: number; at: number } {
  if (text?.dataset.compared === undefined) return anchor
  const { read } = anchor
  if (read && matchShows(text, { block: read.block, start: read.at })) {
    return read
  }
  if (matchShows(text, { block: anchor.block, start: anchor.at })) return anchor
  const child = topChild(text)
  return (child && readOnPage(text, flowOf(text), child)) ?? anchor
}

/** Whether `rect` reaches onto the page, or the screen, now showing. */
function reachesScreen(text: HTMLElement, rect: DOMRect): boolean {
  const flow = flowOf(text)
  const box = text.getBoundingClientRect()
  // Reaching in by more than a pixel, as `topBlock` counts, since a scroll
  // lands on a whole pixel and a line can sit a fraction above it.
  return (
    blockEnd(flow, rect) > blockStart(flow, box) + 1 &&
    blockStart(flow, rect) < blockEnd(flow, box) - 1
  )
}

/**
 * Where to keep the reader as the text is laid out again: `anchor` while its
 * character is still on the page, so sizing the text up and back down returns
 * to the page it began on rather than creeping back a page at a time, and the
 * top of the page once a turn or a scroll has taken it away. Placed `whole`,
 * since what follows lays the text out afresh.
 */
export function kept(text: HTMLElement | null, anchor: Anchor): Anchor {
  return whole(shows(text, anchor) ? anchor : anchorOf(text))
}

/**
 * Bring block `block` to the top of `text`: paged, the page its first line is
 * on. With `at`, the page or the line its character `at` is on instead;
 * with an anchor's `figure`, the page or the place that figure is at; with
 * its `into`, that far into its box; and with its `read`, while that character
 * is drawn, the page holding it, whatever the fraction would name.
 */
export function show(
  text: HTMLElement | null,
  block: number,
  at?: number,
  { figure, into, read }: Pick<Anchor, 'figure' | 'into' | 'read'> = {},
) {
  if (!text) return
  const flow = flowOf(text)
  const character = read && readRect(text, read)
  const fraction = character ? undefined : into
  const rect =
    character ??
    (figure !== undefined || into !== undefined
      ? boxOf(text, { block, at: at ?? 0, figure })
      : charAt(text, block, at))
  const from = rect && along(text, flow, blockStart(flow, rect))
  const past = rect
    ? (fraction ?? 0) * (blockEnd(flow, rect) - blockStart(flow, rect))
    : 0
  if (flow.paged) {
    const size = pageSize(text, flow)
    // A row's `into` comes back to the very start of the page it was taken
    // on, which rounding can leave a hair short of, on the page before.
    const page =
      from === undefined
        ? pageOf(text, block, 'first')
        : Math.floor((from + past + (fraction ? 0.5 : 0)) / size)
    setProgress(text, page * size, flow)
  } else if (rect && from !== undefined) {
    // Any place at or before the start of the text's first item is set at 0,
    // the text's very start, so it moves by no more than the room before
    // that box. At 0 the browser's scroll anchoring holds still; at an offset
    // it holds the words on screen, so a figure still loading, which scrolled
    // has no size until it does, would carry the screen past it as it grows.
    const first = firstItem(text)?.getBoundingClientRect()
    const opens =
      first !== undefined &&
      from + past <= along(text, flow, blockStart(flow, first)) + HAIR
    setProgress(text, opens ? 0 : from + past, flow)
  } else {
    holding(text, block)?.scrollIntoView({ block: 'start' })
  }
}

/**
 * How far a box may lie over an edge and still count as inside it: a scroll
 * lands on a whole pixel, and a line can sit a fraction past one.
 */
const HAIR = 0.5

/** A stretch of the reading axis, as `blockStart` and `blockEnd` measure it. */
type Span = [start: number, end: number]

/** `spans` less the stretch from `from` to `to`. */
const without = (spans: Span[], [from, to]: Span): Span[] =>
  spans
    .flatMap(([start, end]): Span[] => [
      [start, Math.min(end, from)],
      [Math.max(start, to), end],
    ])
    .filter(([start, end]) => end > start)

/**
 * Move `text` by the least that shows `word`. Scrolled, that is the shortest
 * scroll along the reading axis that leaves all of it in the text's box and
 * clear of `covers`, the boxes drawn over the text. Nothing moves where it is
 * in sight already, where it is all on the screen with no cover over any of
 * its boxes, or where no such scroll exists, since one that cannot clear it
 * would lose the reader's place for nothing: a cover as wide as vertical text
 * lies over the same lines however far the text is scrolled. Paged, it is the
 * page `word` starts on, whatever is drawn over that page.
 */
export function bringIntoSight(
  text: HTMLElement | null,
  word: Range,
  covers: DOMRect[],
) {
  // jsdom measures no range.
  if (!text || typeof word.getClientRects !== 'function') return
  const rects = [...word.getClientRects()]
  if (rects.length === 0) return
  const flow = flowOf(text)
  if (flow.paged) {
    // Its own page, where it is on already, is no move at all.
    const size = pageSize(text, flow)
    const page = Math.floor(
      along(text, flow, blockStart(flow, rects[0])) / size,
    )
    setProgress(text, page * size, flow)
    return
  }
  const box = text.getBoundingClientRect()
  const screen: Span = [blockStart(flow, box), blockEnd(flow, box)]
  const from = Math.min(...rects.map((rect) => blockStart(flow, rect)))
  const to = Math.max(...rects.map((rect) => blockEnd(flow, rect)))
  // Only what lies over `word` across the reading axis can hide it there.
  const over = covers.filter((cover) =>
    rects.some((rect) =>
      sideways(flow)
        ? cover.top < rect.bottom && rect.top < cover.bottom
        : cover.left < rect.right && rect.left < cover.right,
    ),
  )
  const free = over.reduce<Span[]>(
    (spans, cover) =>
      without(spans, [blockStart(flow, cover), blockEnd(flow, cover)]),
    [screen],
  )
  const inSight = free.some(
    ([start, end]) => from >= start - HAIR && to <= end + HAIR,
  )
  // A word broken over two lines can have a cover level with one piece and
  // across from the other while lying over neither.
  const uncovered = !rects.some((rect) =>
    covers.some(
      (cover) =>
        cover.left < rect.right &&
        rect.left < cover.right &&
        cover.top < rect.bottom &&
        rect.top < cover.bottom,
    ),
  )
  const onScreen = from >= screen[0] - HAIR && to <= screen[1] + HAIR
  if (inSight || (uncovered && onScreen)) return
  const back = progress(text, flow)
  const on = extent(text, flow) - pageSize(text, flow) - back
  const moves = free
    .filter(([start, end]) => end - start >= to - from)
    .map(([start, end]) =>
      from < start ? Math.floor(from - start) : Math.ceil(to - end),
    )
    .filter((move) => move >= -back - 1 && move <= on + 1)
  if (moves.length === 0) return
  addProgress(
    text,
    moves.reduce((a, b) => (Math.abs(b) < Math.abs(a) ? b : a)),
    flow,
  )
}

/** How far into all of `text` the screen position `edge` is, along its reading axis. */
function along(text: HTMLElement, flow: Flow, edge: number): number {
  return (
    edge - blockStart(flow, text.getBoundingClientRect()) + progress(text, flow)
  )
}

/**
 * The box of the character a place names, where it names one: in `block`'s
 * own words, or in the compared row holding it. With no `at`, or at the very
 * start of a block drawn on its own, the block is placed whole instead.
 */
function charAt(
  text: HTMLElement,
  block: number,
  at: number | undefined,
): DOMRect | undefined {
  if (at === undefined) return undefined
  const words = (at > 0 && wordsOf(text, block)) || rowWords(text, block, at)
  return words ? charRect(words, at) : undefined
}

/**
 * Block `block`'s words in the first column of the compared row holding it,
 * the column read, so a place inside a row taller than the screen is brought
 * onto it. Character 0 of the row's own block is the row's start: that row is
 * placed whole, with the figures it sets before those words.
 */
function rowWords(
  text: HTMLElement,
  block: number,
  at: number,
): HTMLElement | undefined {
  const row = holding(text, block) as HTMLElement | undefined
  if (text.dataset.compared === undefined || !row) return undefined
  if (at === 0 && row.dataset.block === String(block)) return undefined
  return readWords(row, block)
}

/** What `data-pick` starts with on the words of a compared row's first column, the column read. */
const READ = 'left:'

/** Block `block`'s words in the column read of compared row `row`. */
function readWords(
  row: Element | undefined,
  block: number,
): HTMLElement | undefined {
  return (
    row?.querySelector<HTMLElement>(`[data-pick="${READ}${block}"]`) ??
    undefined
  )
}

/** The box of an anchor's `read` character, where it is drawn. */
function readRect(
  text: HTMLElement,
  { block, at }: NonNullable<Anchor['read']>,
): DOMRect | undefined {
  const words = readWords(holding(text, block), block)
  return words && charRect(words, at)
}

/**
 * Block `block`'s own words, where `text` draws that block on its own. A
 * compared row holds several blocks and is placed by its block alone.
 */
function wordsOf(text: HTMLElement, block: number): HTMLElement | undefined {
  const held = holding(text, block) as HTMLElement | undefined
  if (held?.dataset.block !== String(block)) return undefined
  return held.querySelector<HTMLElement>(':scope > [data-text]') ?? undefined
}

/**
 * The text nodes of a block's own words, in order: everything in its
 * `[data-text]` but what is set among them and is not theirs, a peek, marked
 * `data-aside`. Every count of a block's characters goes through this, so a
 * note's run and the reader's place mean the same with a peek open or not.
 */
export function wordNodes(words: Element): Text[] {
  const walker = document.createTreeWalker(words, NodeFilter.SHOW_TEXT, {
    acceptNode: (node) =>
      node.parentElement?.closest('[data-aside]')
        ? NodeFilter.FILTER_REJECT
        : NodeFilter.FILTER_ACCEPT,
  })
  const out: Text[] = []
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    out.push(node as Text)
  }
  return out
}

/**
 * The box of character `at` of `words`, across the marks a highlight splits
 * it into; none where the browser cannot measure a range, as jsdom cannot.
 */
function charRect(words: HTMLElement, at: number): DOMRect | undefined {
  let left = at
  for (const node of wordNodes(words)) {
    if (left < node.length) return glyphRect(node, left)
    left -= node.length
  }
  return undefined
}

function glyphRect(node: Text, at: number): DOMRect | undefined {
  // The digits of an upright number share one column's width between
  // them, so each alone would leave half the column off the screen.
  const upright = node.parentElement?.closest('.book-upright')
  if (upright) return upright.getBoundingClientRect()
  const range = document.createRange()
  range.setStart(node, at)
  range.setEnd(node, at + 1)
  if (typeof range.getClientRects !== 'function') return undefined
  return range.getClientRects()[0] ?? range.getBoundingClientRect()
}

/**
 * The screen, from 0, that block `block`'s first or last line is on: a page,
 * the text's own width, or vertical its own height, since its column gap is
 * its two paddings, or on a spread the spread of two pages holding it.
 */
function pageOf(text: HTMLElement, block: number, line: 'first' | 'last') {
  return pageHolding(text, holding(text, block), line)
}

/**
 * The page child `held` of `text` starts on, or ends on (`itemEnd`), by
 * `line`, in screens, or in pages of `unit` where given.
 */
function pageHolding(
  text: HTMLElement,
  held: Element | undefined,
  line: 'first' | 'last',
  unit?: number,
) {
  const flow = flowOf(text)
  const size = unit ?? pageSize(text, flow)
  if (!held || size <= 0) return 0
  const edge =
    line === 'first'
      ? blockStart(
          flow,
          held.getClientRects()[0] ?? held.getBoundingClientRect(),
        )
      : endOf(flow, held) - 1
  return Math.floor(along(text, flow, edge) / size)
}

/**
 * Where a paged reader is, counted in pages from 1: in the book, and in its
 * chapter. On a spread, `to` is its second page where that is one of the
 * book's, and the chapter's where it is that chapter's too, so a spread with
 * an empty page reads as its one page.
 */
export interface Pages {
  at: number
  to?: number
  of: number
  chapter?: { at: number; to?: number; of: number }
}

/**
 * `text`'s pages, with block `top` at the top, its chapter from its entry's
 * first line to the last line before the next; none when it is not paged.
 * Counted at the pitch, less the blank before a cover, so a page has the
 * same number with one page and with two.
 */
export function pagesOf(
  text: HTMLElement | null,
  entries: Entry[],
  top: number,
): Pages | undefined {
  if (!text) return undefined
  const flow = flowOf(text)
  const size = pitchOf(text, flow)
  if (!flow.paged || size <= 0) return undefined
  const blank = blankBefore(text)
  const of = pageCount(text, flow)
  const page = pageShown(text, flow)
  // A spread's first page is an even one, so the page after it is its second,
  // where that is one of the book's and not the room `::after` leaves. Where
  // the page showing is odd, it is itself the second, after the blank.
  const second =
    flow.spread && page % 2 === 0 && page + 1 - blank < of
      ? page + 1
      : undefined
  const numbered = (p: number) => p - blank + 1
  const book = {
    at: numbered(page),
    ...(second !== undefined && { to: numbered(second) }),
    of,
  }
  const reading = entryAt(entries, top)
  const entry = entries[reading]
  if (!entry) return book
  const next = entries[reading + 1]
  // A chapter opens with the pages of figures alone before its heading, a
  // cover, a frontispiece or maps, as the place on one names the heading's
  // block: counted from the heading, their pages would be the chapter's 0th
  // and before. A page that also holds the text before the figures is that
  // text's, as the place there names its block, so the count goes back no
  // further than the page after the one that text ends on. Figures in a flow
  // of their own open the chapter after them, whatever set them apart
  // (`nearBlock`); those ending a flow that holds a block close its chapter.
  const heading = holding(text, entry.block)
  let opening = heading
  while (opening) {
    const back = itemBefore(opening)
    if (!back?.hasAttribute('data-figure')) break
    const crosses = back.parentElement !== opening.parentElement
    if (crosses && !figuresOnly(back.parentElement)) break
    opening = back
  }
  const before = opening && itemBefore(opening)
  let first = pageHolding(text, heading, 'first', size)
  if (opening !== heading) {
    first = before
      ? Math.min(first, pageHolding(text, before, 'last', size) + 1)
      : pageHolding(text, opening, 'first', size)
  }
  const last = next
    ? pageHolding(text, closing(holding(text, next.block - 1)), 'last', size)
    : blank + of - 1
  // The chapter read can open on the spread's second page, where a placing
  // names a block of it without turning the page: it is counted from there.
  const from = Math.max(page, first)
  return {
    ...book,
    chapter: {
      at: from - first + 1,
      ...(second !== undefined &&
        second > from &&
        second <= last && { to: second - first + 1 }),
      of: last - first + 1,
    },
  }
}

/**
 * `item`, or where only figures follow it to its flow's end, the last of
 * them: a chapter's closing pictures, counted on its pages, as a picture
 * stays with the file it came from: only a file's end leaves figures at the
 * end of a flow that holds a block (`beforeFigures` in `bookFlows.ts`).
 * Figures a block follows in the flow open what comes after them (`pagesOf`'s
 * walk).
 */
function closing(item: Element | undefined): Element | undefined {
  let end = item
  while (end?.nextElementSibling?.hasAttribute('data-figure')) {
    end = end.nextElementSibling
  }
  return end?.nextElementSibling ? item : end
}

/** Whether `flow` holds figures and nothing else. */
function figuresOnly(flow: Element | null): boolean {
  return (
    flow !== null &&
    [...flow.children].every((item) => item.hasAttribute('data-figure'))
  )
}

/** The browser is still scrolling to this page's offset. */
function pendingSlideTarget(
  text: HTMLElement,
  current: number,
): number | undefined {
  const pending = slidingTo.get(text)
  if (!pending?.canMove || Math.abs(current - pending.target) <= 1) {
    return undefined
  }
  if (pending.destination && text.dataset.vertical !== undefined) {
    return activeSlideTarget(text)
  }
  return performance.now() - pending.at < SLIDE_SETTLE_MS
    ? pending.target
    : undefined
}

/** The target of a slide awaiting its landing or native scrollend. */
export function activeSlideTarget(text: HTMLElement): number | undefined {
  const slide = slidingTo.get(text)
  // Native scrollend clears an interrupted slide even when it misses.
  return slide?.canMove &&
    ('onscrollend' in text || performance.now() - slide.at < SLIDE_SETTLE_MS)
    ? slide.target
    : undefined
}

/** Find the new page of the intended passage if the original page lost it. */
function slidePage(
  text: HTMLElement,
  flow: Flow,
  target: number,
  destination: Anchor,
): number {
  const read = destination.read && readRect(text, destination.read)
  const rect = read ?? boxOf(text, destination)
  if (!rect) return target
  const size = pageSize(text, flow)
  const from = along(text, flow, blockStart(flow, rect))
  const end = along(text, flow, blockEnd(flow, rect))
  if (!read && destination.into !== undefined) {
    return (
      Math.floor((from + destination.into * (end - from) + HAIR) / size) * size
    )
  }
  return end > target + 1 && from < target + size - 1
    ? target
    : Math.floor(from / size) * size
}

/** A shrinking range can put the text at the target without a turn. */
function slideClamped(
  text: HTMLElement,
  flow: Flow,
  previous: number,
  current: number,
) {
  const limit = Math.max(0, extent(text, flow) - pageSize(text, flow))
  return previous > limit && Math.abs(current - limit) <= 1
}

function awaitingSlideClamp(text: HTMLElement, flow: Flow, current: number) {
  const slide = slidingTo.get(text)
  return (
    slide !== undefined &&
    Math.abs(current - slide.target) <= 1 &&
    activeSlideTarget(text) !== undefined &&
    slideClamped(text, flow, slide.previous, current)
  )
}

/** Whether the reader should leave observation to the native scroll. */
export function awaitsSlideLanding(text: HTMLElement): boolean {
  if (!slidingTo.get(text)?.canMove) return false
  const flow = flowOf(text)
  const current = progress(text, flow)
  return (
    pendingSlideTarget(text, current) !== undefined ||
    (flow.paged && awaitingSlideClamp(text, flow, current))
  )
}

/** Observe a native scroll, and finish an arrived Slide on its intended page. */
export function takeSlideLanding(
  text: HTMLElement,
): { destination?: Anchor; corrected: boolean } | undefined {
  const slide = slidingTo.get(text)
  const target = activeSlideTarget(text)
  if (!slide || target === undefined) return undefined
  const flow = flowOf(text)
  const current = progress(text, flow)
  const previous = slide.previous
  slide.previous = current
  if (Math.abs(current - target) > 1) return undefined
  clearSlideTarget(text)
  if (slideClamped(text, flow, previous, current)) return undefined
  const { destination } = slide
  const page = destination ? slidePage(text, flow, target, destination) : target
  if (page !== target) setProgress(text, page, flow)
  return { destination, corrected: progress(text, flow) !== current }
}

export function clearSlideTarget(text: HTMLElement) {
  slidingTo.delete(text)
}

/**
 * Whether a scroll of paged `text` is its last turn's, asked once as each
 * scroll is heard. A slide sends many, up to the page turned to, and turns
 * made faster than scrolls are heard share one. Past that page, or once the
 * text has reached it, or been placed since, it is something else that moved
 * the text: the browser finding a word, say.
 */
export function turning(text: HTMLElement): boolean {
  const to = turningTo.get(text)
  if (to === undefined) return false
  const at = progress(text)
  if (at >= to - HAIR) turningTo.delete(text)
  return at <= to + 1
}

/**
 * Turn `by` pages, or `by` spreads of two, or scroll `by` screens less a
 * line's worth, so one carries over. Paged turns follow `transition`:
 * `instant` jumps at once, `slide` smooth-scrolls along the reading axis
 * (snapping cleanly if a second turn arrives mid-flight, matching iOS), and
 * `fade` jumps and fades the flow content in so the page ground never flashes.
 */
export function turn(
  text: HTMLElement | null,
  by: number,
  transition: PageTransition = 'instant',
) {
  turnWithResult(text, by, transition)
}

export type TurnOutcome = 'moved' | 'boundary' | 'in-flight'

function lastTurn(text: HTMLElement, flow: Flow): number {
  if (flow.spread) {
    // Past the last spread holding a page is only the room ::after leaves.
    return Math.floor((blankBefore(text) + pageCount(text, flow) - 1) / 2)
  }
  return extent(text, flow) > 0
    ? pageCount(text, flow) - 1
    : Number.POSITIVE_INFINITY
}

function turnTarget(base: number, size: number, by: number, last: number) {
  return Math.max(0, Math.min(Math.round(base / size) + by, last)) * size
}

/** Whether a turn in either direction would still be at the same page or spread. */
export function pagedTurnEdges(text: HTMLElement) {
  const flow = flowOf(text)
  const size = pageSize(text, flow)
  if (!flow.paged || size <= 0) return { atStart: false, atEnd: false }
  const current = progress(text, flow)
  const last = lastTurn(text, flow)
  return {
    atStart: Math.abs(turnTarget(current, size, -1, last) - current) < 1,
    atEnd: Math.abs(turnTarget(current, size, 1, last) - current) < 1,
  }
}

export function turnWithResult(
  text: HTMLElement | null,
  by: number,
  transition: PageTransition = 'instant',
): TurnOutcome {
  if (!text || by === 0) return 'in-flight'
  const flow = flowOf(text)
  const size = pageSize(text, flow)
  const current = progress(text, flow)
  if (!flow.paged) {
    if (
      size > 0 &&
      (by < 0 ? current <= 2 : current >= extent(text, flow) - size - 2)
    ) {
      return 'boundary'
    }
    addProgress(text, by * size * 0.9, flow)
    return 'moved'
  }
  if (size <= 0) return 'in-flight'
  const pending =
    transition === 'slide' ? pendingSlideTarget(text, current) : undefined
  const destination =
    pending === undefined ? undefined : slidingTo.get(text)?.destination
  const base =
    pending === undefined
      ? current
      : destination
        ? slidePage(text, flow, pending, destination)
        : pending
  const target = turnTarget(base, size, by, lastTurn(text, flow))
  if (Math.abs(target - base) < 1) {
    if (pending !== undefined) {
      // A repeat at the boundary leaves a vertical Slide running, and snaps
      // horizontal slides to their target without arming the volume boundary.
      if (!flow.vertical) setProgress(text, target, flow, true)
      return 'in-flight'
    }
    if (
      flow.vertical &&
      transition === 'slide' &&
      awaitingSlideClamp(text, flow, current)
    ) {
      // Leave the trusted scroll to reject this passive clamp.
      return 'in-flight'
    }
    if (transition === 'instant') {
      // The turn that reached this edge may not have been heard yet, and its
      // scroll is still its own.
      setProgress(text, target, flow, turningTo.get(text) === target)
      return 'boundary'
    }
    slidingTo.delete(text)
    if (transition !== 'fade') cancelFade(text)
    return 'boundary'
  }
  if (transition === 'slide' && pending === undefined) {
    cancelFade(text)
    // At a clamped boundary a no-op will have no scrollend to clear it.
    const canMove =
      !flow.vertical ||
      current !== Math.min(target, Math.max(0, extent(text, flow) - size))
    // The requested page can be beyond the new limit without moving the text.
    if (!canMove && awaitingSlideClamp(text, flow, current)) return 'in-flight'
    slidingTo.set(text, {
      target,
      at: performance.now(),
      canMove,
      previous: current,
      destination:
        flow.vertical && canMove ? anchorAt(text, target - current) : undefined,
    })
    turningTo.set(text, target)
    if (!sideways(flow)) text.scrollTo({ top: target, behavior: 'smooth' })
    else {
      text.scrollTo({
        left: flow.vertical ? -target : target,
        behavior: 'smooth',
      })
    }
    return 'moved'
  }
  setProgress(text, target, flow, true)
  if (transition === 'fade' && Math.abs(progress(text, flow) - current) >= 1) {
    fadeFlows(text)
  }
  return 'moved'
}

/**
 * The reading area `text` is set in, whose thirds a tap is read by: the box
 * of `.book-area`, its parent, less the room `book.css` keeps beside it for a
 * docked panel as the text's margin. Paged on a wide window the text is a
 * column narrower than that, and the room either side of it is the page's
 * too, so the thirds are the area's and not the column's.
 */
export function readingArea(text: HTMLElement): {
  left: number
  right: number
} {
  const box = (text.parentElement ?? text).getBoundingClientRect()
  const style = getComputedStyle(text)
  return {
    left: box.left + (Number.parseFloat(style.marginLeft) || 0),
    right: box.right - (Number.parseFloat(style.marginRight) || 0),
  }
}

/**
 * Whether a press on `target` at `x` is on the page `text` shows: on the
 * text, or on its parent's own room beside it inside the reading area. The
 * room beside a docked panel is not the page's, nor is a bar or a panel.
 */
export function onPage(
  text: HTMLElement | null,
  target: EventTarget | null,
  x: number,
): boolean {
  if (!text || !(target instanceof Node)) return false
  if (text.contains(target)) return true
  if (target !== text.parentElement) return false
  const area = readingArea(text)
  return x >= area.left && x < area.right
}

/**
 * The pages a tap at `x` turns: back on the reading area's left third, on on
 * the right, none between or unpaged. Vertical the other way about, since its
 * lines are read right to left and a printed one's pages are turned leftward.
 */
export function pageTurnedBy(text: HTMLElement | null, x: number): number {
  if (!text) return 0
  const flow = flowOf(text)
  if (!flow.paged) return 0
  const area = readingArea(text)
  const at = (x - area.left) / (area.right - area.left)
  const on = flow.vertical ? -1 : 1
  return at < 1 / 3 ? -on : at > 2 / 3 ? on : 0
}

/**
 * Whether the point `x`, `y` on the screen is on the picture `image` draws:
 * not on the room `object-fit: contain` leaves around it in its own box, and
 * not on an image not drawn yet, which has no picture to be on. The picture
 * is centred in its box, as `paintedBox` reckons it.
 */
export function onPicture(
  image: HTMLImageElement | null,
  x: number,
  y: number,
): boolean {
  if (!image || image.naturalWidth <= 0 || image.naturalHeight <= 0) {
    return false
  }
  const box = image.getBoundingClientRect()
  const at = pointInSlot(
    { x: x - box.left, y: y - box.top },
    paintedBox(
      { w: image.naturalWidth, h: image.naturalHeight },
      { w: box.width, h: box.height },
    ),
  )
  return at.x >= 0 && at.x <= 1 && at.y >= 0 && at.y <= 1
}

/**
 * Whether a press at `x`, `y` on `figure`, a page image on a paged text,
 * follows the link its picture is set in. Nothing on it opens it, its page
 * already sizing it as the comic reader sizes a page, so a press does
 * something of its own only on a linked one, on its picture (`onPicture`),
 * and in the reading area's middle third, since the outer thirds turn the
 * page.
 */
export function onPageLink(
  text: HTMLElement | null,
  figure: Element,
  x: number,
  y: number,
): boolean {
  return (
    pageTurnedBy(text, x) === 0 &&
    onPicture(figure.querySelector('a[data-link] img'), x, y)
  )
}

/**
 * Whether `image`, newly loaded, can have moved `anchor` off its page: paged
 * only, since scrolled the browser's own scroll anchoring holds the line the
 * reader is on, and only an image before the row the reader is at or in it.
 * That row is the one holding `read` where the anchor has it, which can be
 * later than the anchor's own, and an image between the two moves what is read.
 */
export function movesAnchor(
  text: HTMLElement | null,
  anchor: Anchor,
  image: Element,
): boolean {
  if (!text || !flowOf(text).paged) return false
  const held = holding(text, anchor.read?.block ?? anchor.block)
  if (!held) return true
  return (
    held.contains(image) ||
    (held.compareDocumentPosition(image) & Node.DOCUMENT_POSITION_PRECEDING) !==
      0
  )
}

/**
 * The item of `text` that holds block `block`: the last that starts at or
 * before it. The items run in block order, blocks or compared rows with
 * figures between them that name no block, so the item is found by halving
 * rather than by reading every one: a placing and a page turn each ask for it
 * several times, and an edition runs to thousands of blocks. First the flow,
 * by the first block each names, flows of figures alone passed over, then
 * the item in it.
 */
function holding(text: HTMLElement | null, block: number): Element | undefined {
  if (!text) return undefined
  const flows = flowsIn(text)
  // One flow is not searched, since its first block would be looked for past
  // its opening figures, which the search in it reads again.
  const flow =
    flows.length === 1
      ? flows[0]
      : flows[lastStartingBy(flows.length, (i) => firstNamed(flows[i]), block)]
  const items = flow?.children
  return items?.[lastStartingBy(items.length, (i) => named(items[i]), block)]
}

/** The block `item` names, or NaN where it names none, as a figure does. */
const named = (item: Element) => Number((item as HTMLElement).dataset.block)

/** The first block `flow` names, or NaN where it holds figures alone. */
function firstNamed(flow: Element): number {
  for (const item of flow.children) {
    const block = named(item)
    if (!Number.isNaN(block)) return block
  }
  return Number.NaN
}

/**
 * Of `count` things in block order, the last that starts at or before block
 * `block`, by the block the i-th names, `blockOf(i)`, NaN for none; -1 where
 * none does. The one found names a block itself: were it one naming none,
 * the one it is followed by would be past `block` too.
 */
function lastStartingBy(
  count: number,
  blockOf: (i: number) => number,
  block: number,
): number {
  // The block named by the first from `i` that names one, looked for no
  // further than `end`: the first from `end` on that names a block names
  // one past `block`, so a run naming none reaching `end` is past it too,
  // and is not read again at every halving.
  const from = (i: number, end: number) => {
    for (let at = i; at < end; at++) {
      const found = blockOf(at)
      if (!Number.isNaN(found)) return found
    }
    return Number.POSITIVE_INFINITY
  }
  let low = 0
  let high = count
  while (low < high) {
    const middle = Math.floor((low + high) / 2)
    if (from(middle, high) <= block) low = middle + 1
    else high = middle
  }
  return low - 1
}
