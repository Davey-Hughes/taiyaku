import type { Block, Edition } from './book'
import { bookTextModule } from './modules/bookText'

/**
 * The base budget for a one-page flow, a figure's cost and a block's cost
 * beside its text, in units. The budget limits a flow's length along its
 * columns because WebKit stops painting long paged boxes. See O831 in
 * the project notes for the calibration and its limits.
 */
export const FLOW_UNITS = 50_000
export const FIGURE_UNITS = 350
export const BLOCK_UNITS = 14

/**
 * The characters a line sets about twice as wide as a Latin letter. One
 * outside the Basic Multilingual Plane is two UTF-16 code units, so it counts
 * two whether wide or not.
 */
const WIDE: readonly (readonly [number, number])[] = [
  [0x1100, 0x11ff], // Hangul jamo
  [0x2e80, 0x2fdf], // CJK radicals
  [0x3000, 0x303f], // CJK punctuation
  [0x3040, 0x30ff], // kana
  [0x3130, 0x318f], // Hangul compatibility jamo
  [0x31f0, 0x31ff], // katakana extensions
  [0x3400, 0x4dbf], // CJK ideographs, extension A
  [0x4e00, 0x9fff], // CJK ideographs
  [0xac00, 0xd7af], // Hangul syllables
  [0xf900, 0xfaff], // CJK compatibility ideographs
  [0xff01, 0xff60], // fullwidth forms
  [0xffe0, 0xffe6], // fullwidth signs
]

/** Everything but `WIDE`, as a pattern: one native pass over a book's whole text rather than a loop over its characters, which a long book makes slow. */
const NOT_WIDE = new RegExp(
  `[^${WIDE.map(([from, to]) => `\\u{${from.toString(16)}}-\\u{${to.toString(16)}}`).join('')}]+`,
  'gu',
)

/** `text`'s cost in units: a wide character two, every other UTF-16 code unit one. */
export function textUnits(text: string): number {
  return text.length + text.replace(NOT_WIDE, '').length
}

/**
 * The units a flow holds at `lineSpacing`. Lines spaced wider than the
 * default take more of the flow per unit, so the budget shrinks in
 * proportion; spaced closer it does not grow, the default being the case the
 * constants were set at. A spread halves the available page size; ordinary
 * horizontal spreads need a smaller budget still because large wide glyphs
 * can fit only one to a line in a narrow column. Window size, text size and
 * margins stay out of the budget so changing them does not move the cuts.
 */
export function budget(
  lineSpacing: number,
  layout: 'single' | 'horizontal-spread' | 'other-spread',
): number {
  const usual = bookTextModule.defaults.lineSpacing
  // A stored spacing is not checked on reading: NaN would cut nothing,
  // and infinity would cut every piece.
  const spacing = Number.isFinite(lineSpacing) ? lineSpacing : usual
  const units = {
    single: FLOW_UNITS,
    'horizontal-spread': 10_000,
    'other-spread': FLOW_UNITS / 2,
  }[layout]
  return Math.floor((units * usual) / Math.max(usual, spacing))
}

/** What a flow is cut from: a block, a figure, or in compared a row. */
export interface Piece {
  units: number
  /** Whether it is its document's first piece. */
  opens: boolean
  /** Whether a long document is better cut before it. */
  heading: boolean
  /** Whether it is a figure, which inside a document goes with the piece it is set before. */
  figure: boolean
}

/**
 * The indexes of `pieces` where flows start, ascending and from 0, or none
 * for no pieces. With `chapters` every document starts a flow; without,
 * whole documents run together and a flow closes before the document that
 * would take it past `budget`. A document longer than `budget` starts a
 * flow and is cut inside, and with `chapters` off the documents after it may
 * join its tail. A block is never split, so a piece longer than `budget` is
 * a flow of its own.
 */
export function cuts(
  pieces: readonly Piece[],
  chapters: boolean,
  budget: number,
): number[] {
  if (pieces.length === 0) return []
  const starts = [0]
  let start = 0
  let used = 0
  for (let first = 0; first < pieces.length; ) {
    let end = first + 1
    let size = pieces[first].units
    while (end < pieces.length && !pieces[end].opens)
      size += pieces[end++].units
    if (first > start && (chapters || used + size > budget)) {
      starts.push(first)
      start = first
      used = 0
    }
    for (let i = first; i < end; i++) {
      while (i > start && used + pieces[i].units > budget) {
        const [cut, offset] = cutInside(pieces, start, i, used, budget)
        starts.push(cut)
        start = cut
        used -= offset
      }
      used += pieces[i].units
    }
    first = end
  }
  return starts
}

/**
 * Where to cut the flow from `start`, `used` units long, that piece `i`
 * would take past `budget`, and the cut's offset in it: before the last
 * heading at least half the budget in, so a section starts its own flow
 * without leaving the one before it short, else before `i`.
 */
function cutInside(
  pieces: readonly Piece[],
  start: number,
  i: number,
  used: number,
  budget: number,
): [number, number] {
  let offset = used
  for (let j = i - 1; j > start; j--) {
    offset -= pieces[j].units
    if (offset < budget / 2) break
    if (pieces[j].heading) return beforeFigures(pieces, start, j, offset)
  }
  return beforeFigures(pieces, start, i, used)
}

/**
 * The cut before piece `at`, `offset` units into the flow from `start`,
 * moved back over the figures set just before it, so they open the new flow
 * with what they are set before: no flow that holds a block ends on a figure
 * inside a document, and one that does ends its document, whose closing
 * pictures they are (`closing` in `bookPages.ts`). Where the flow holds
 * only those figures the cut stays before `at`, as no flow may pass the
 * budget: the figures are then a flow of their own, which opens what follows
 * it (`nearBlock`, `pagesOf`'s walk).
 */
function beforeFigures(
  pieces: readonly Piece[],
  start: number,
  at: number,
  offset: number,
): [number, number] {
  let cut = at
  let before = offset
  while (cut > start && pieces[cut - 1].figure) before -= pieces[--cut].units
  return cut > start ? [cut, before] : [at, offset]
}

/** One flow's share of an edition: blocks `[from, to)` and figures `[figuresFrom, figuresTo)` of `edition.figures`. */
export interface FlowSpan {
  from: number
  to: number
  figuresFrom: number
  figuresTo: number
}

/**
 * `edition` cut into flows, its figures and blocks taken in reading order,
 * each figure just before the block it is set before. A block costs its
 * text, `BLOCK_UNITS`, `FIGURE_UNITS` for each image set in it and
 * `extra(i)` for what is drawn with it (interlinear's translation); a figure
 * costs `FIGURE_UNITS`. A figure belongs to the document it was read from,
 * or, sent without one, to its `before` block's, so a chapter's closing
 * figure ends that chapter's flow, unless the budget cuts before it. An
 * edition sent without `document_starts` is one document.
 */
export function flowSpans(
  edition: Edition,
  chapters: boolean,
  budget: number,
  extra?: (block: number) => number,
): FlowSpan[] {
  const { blocks } = edition
  const figures = edition.figures ?? []
  const starts = edition.document_starts ?? []
  const pieces: Piece[] = []
  /** The blocks and the figures before each piece, and after the last. */
  const before: [number, number][] = []
  /** Block `i`'s document. */
  let current = 0
  let previous = -1
  let f = 0
  for (let i = 0; i <= blocks.length; i++) {
    while (current + 1 < starts.length && starts[current + 1] <= i) current++
    while (
      f < figures.length &&
      (i === blocks.length || figures[f].before <= i)
    ) {
      const own = starts.length === 0 ? 0 : (figures[f].document ?? current)
      before.push([i, f])
      pieces.push({
        units: FIGURE_UNITS,
        opens: own !== previous,
        heading: false,
        figure: true,
      })
      previous = own
      f++
    }
    if (i === blocks.length) break
    const units = blockUnits(blocks[i]) + (extra?.(i) ?? 0)
    before.push([i, f])
    pieces.push({
      units,
      opens: current !== previous,
      heading: blocks[i].heading,
      figure: false,
    })
    previous = current
  }
  before.push([blocks.length, figures.length])
  return cuts(pieces, chapters, budget).map((cut, k, all) => {
    const [from, figuresFrom] = before[cut]
    const [to, figuresTo] = before[all[k + 1] ?? pieces.length]
    return { from, to, figuresFrom, figuresTo }
  })
}

/** `block`'s cost: its text, `BLOCK_UNITS` and `FIGURE_UNITS` for each image set in it. */
export function blockUnits(block: Block): number {
  const images =
    block.marks?.filter((mark) => mark.kind === 'image').length ?? 0
  return textUnits(block.text) + BLOCK_UNITS + FIGURE_UNITS * images
}

/**
 * The indexes of compared `rows` where flows start, each row cut whole as a
 * piece of `units(row)`, so a figure stays in the row that draws it. A row
 * opens a document of `read`, the edition of the rows' first column, when
 * one of its `document_starts` other than the first lies in that column's
 * `[start, end)`, and is a heading when that column's first block is.
 */
export function rowStarts(
  rows: readonly [number, number][][],
  read: Edition,
  units: (row: number) => number,
  chapters: boolean,
  budget: number,
): number[] {
  const starts = read.document_starts?.slice(1) ?? []
  let next = 0
  const pieces = rows.map(([[from, to]], row): Piece => {
    while (next < starts.length && starts[next] < from) next++
    const opens = next < starts.length && starts[next] < to
    const heading = from < to && read.blocks[from].heading
    return { units: units(row), opens, heading, figure: false }
  })
  return cuts(pieces, chapters, budget)
}
