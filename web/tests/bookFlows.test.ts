import { expect, it } from 'vitest'
import type { Block, Edition, Figure } from '../src/book'
import {
  BLOCK_UNITS,
  budget,
  cuts,
  FIGURE_UNITS,
  type FlowSpan,
  flowSpans,
  type Piece,
  rowStarts,
  textUnits,
} from '../src/bookFlows'

const o = { opens: true }
const h = { heading: true }
const fig = { figure: true }

/** A piece of `units`, opening a document, a heading or a figure only where told. */
function p(
  units: number,
  { opens = false, heading = false, figure = false } = {},
): Piece {
  return { units, opens, heading, figure }
}

function block(text: string): Block {
  return { text, heading: false, sentences: [[0, text.length]] }
}

function figure(before: number, document?: number): Figure {
  return {
    before,
    image: before,
    alt: '',
    ...(document !== undefined && { document }),
  }
}

/** `count` blocks of `text`, with `document_starts` only where given. */
function edition(
  count: number,
  text: string,
  starts?: number[],
  figures?: Figure[],
): Edition {
  return {
    label: 'en',
    language: 'en',
    blocks: Array.from({ length: count }, () => block(text)),
    ...(figures && { figures }),
    ...(starts && { document_starts: starts }),
  }
}

it("cuts before every file's first piece when chapters start a page", () => {
  expect(
    cuts([p(100, o), p(200), p(300, o), p(50), p(10, o)], true, 1000),
  ).toEqual([0, 2, 4])
})

it('runs whole files together, closing a flow before the file that would pass the budget', () => {
  expect(cuts([p(600, o), p(300, o), p(200), p(100, o)], false, 1000)).toEqual([
    0, 1,
  ])
})

it("cuts a long file before its last heading in the budget's back half", () => {
  expect(
    cuts([p(300, o), p(300), p(200, h), p(300), p(300)], true, 1000),
  ).toEqual([0, 2])
})

it('cuts again after a heading cut where the piece past the budget still passes it', () => {
  expect(
    cuts([p(300, o), p(300), p(200, h), p(100), p(900)], true, 1000),
  ).toEqual([0, 2, 4])
})

it('but not before one in its front half', () => {
  expect(cuts([p(100, o), p(300, h), p(400), p(400)], true, 1000)).toEqual([
    0, 3,
  ])
})

it('moves a cut before the piece past the budget back over the figures set before it', () => {
  expect(cuts([p(400, o), p(400), p(100, fig), p(300)], true, 1000)).toEqual([
    0, 2,
  ])
})

it('gives the figures set before a block longer than the budget a flow of their own', () => {
  expect(cuts([p(300, o), p(100, fig), p(1200)], true, 1000)).toEqual([0, 1, 2])
})

it('a piece longer than the budget is a flow of its own', () => {
  expect(cuts([p(100, o), p(1500), p(100)], false, 1000)).toEqual([0, 1, 2])
})

it('a file longer than the budget, chapters off, starts a flow and its tail takes the next file', () => {
  expect(cuts([p(200, o), p(700, o), p(700), p(100, o)], false, 1000)).toEqual([
    0, 1, 2,
  ])
})

it('counts a wide character twice', () => {
  expect(textUnits('abc')).toBe(3)
  expect(textUnits('日本')).toBe(4)
  expect(textUnits('かな、')).toBe(6)
  expect(textUnits('Ａ')).toBe(2)
  expect(textUnits('한')).toBe(2)
  expect(textUnits('𠮷')).toBe(2)
})

it('the budget shrinks with line spacing above the default and only then', () => {
  expect(budget(1.6, 'single')).toBe(50000)
  expect(budget(2.4, 'single')).toBe(33333)
  expect(budget(1.2, 'single')).toBe(50000)
})

it('a stored line spacing that is not a finite number reads as the default, so no long file goes uncut', () => {
  for (const spacing of [Number.NaN, Number.POSITIVE_INFINITY]) {
    expect(budget(spacing, 'single'), String(spacing)).toBe(50000)
    expect(budget(spacing, 'other-spread'), String(spacing)).toBe(25000)
    expect(budget(spacing, 'horizontal-spread'), String(spacing)).toBe(10000)
  }
  // Two blocks of 30,000 characters, one file: past the budget together.
  const long = edition(2, 'x'.repeat(30_000), [0])
  expect(flowSpans(long, true, budget(Number.NaN, 'single'))).toEqual([
    { from: 0, to: 1, figuresFrom: 0, figuresTo: 0 },
    { from: 1, to: 2, figuresFrom: 0, figuresTo: 0 },
  ])
})

it('vertical and interlinear spreads halve the single-page budget', () => {
  expect(budget(1.6, 'other-spread')).toBe(25000)
  expect(budget(2.4, 'other-spread')).toBe(16666)
})

it('ordinary horizontal spreads use a smaller budget for narrow columns', () => {
  expect(budget(1.2, 'horizontal-spread')).toBe(10000)
  expect(budget(1.6, 'horizontal-spread')).toBe(10000)
  expect(budget(2.2, 'horizontal-spread')).toBe(7272)
})

it("a closing figure ends its file's flow and an opening one starts the next", () => {
  const cover = { ...figure(0, 0), page: true }
  const e = edition(6, 'text', [0, 0, 3], [cover, figure(3, 1), figure(3, 2)])
  expect(flowSpans(e, true, budget(1.6, 'single'))).toEqual([
    { from: 0, to: 0, figuresFrom: 0, figuresTo: 1 },
    { from: 0, to: 3, figuresFrom: 1, figuresTo: 2 },
    { from: 3, to: 6, figuresFrom: 2, figuresTo: 3 },
  ])
  expect(flowSpans(e, false, budget(1.6, 'single'))).toEqual([
    { from: 0, to: 6, figuresFrom: 0, figuresTo: 3 },
  ])
})

it('a figure set before the heading a long file is cut at opens the new flow', () => {
  // 300 units, a figure, a heading of 100 and 500 more: past the budget of
  // 1000 at the last block, cut at the heading 650 units in, and moved back
  // before the figure, 300 in.
  const e: Edition = {
    label: 'en',
    language: 'en',
    blocks: [
      block('a'.repeat(300 - BLOCK_UNITS)),
      { ...block('H'.repeat(100 - BLOCK_UNITS)), heading: true },
      block('a'.repeat(500 - BLOCK_UNITS)),
    ],
    figures: [figure(1, 0)],
    document_starts: [0],
  }
  expect(flowSpans(e, true, 1000)).toEqual([
    { from: 0, to: 1, figuresFrom: 0, figuresTo: 0 },
    { from: 1, to: 3, figuresFrom: 0, figuresTo: 1 },
  ])
})

it('cuts a run of figures longer than the budget so that no flow passes it', () => {
  // 200 figures before a file's first block are 70,000 units, past a budget
  // of 50,000 with no block among them for a cut to move back to.
  const e = edition(
    3,
    'text',
    [0],
    Array.from({ length: 200 }, () => figure(0, 0)),
  )
  const limit = budget(1.6, 'single')
  const units = ({ from, to, figuresFrom, figuresTo }: FlowSpan) =>
    (figuresTo - figuresFrom) * FIGURE_UNITS +
    e.blocks
      .slice(from, to)
      .reduce((n, { text }) => n + textUnits(text) + BLOCK_UNITS, 0)
  const spans = flowSpans(e, true, limit)
  expect(Math.max(...spans.map(units))).toBeLessThanOrEqual(limit)
  expect(spans).toEqual([
    { from: 0, to: 0, figuresFrom: 0, figuresTo: 142 },
    { from: 0, to: 3, figuresFrom: 142, figuresTo: 200 },
  ])
})

it('an edition with no document starts is one document', () => {
  const cover = { ...figure(0), page: true }
  const e = edition(6, 'text', undefined, [cover, figure(3), figure(3)])
  expect(flowSpans(e, true, budget(1.6, 'single'))).toEqual([
    { from: 0, to: 6, figuresFrom: 0, figuresTo: 3 },
  ])
})

it('a figure sent without its document goes with the block it is set before', () => {
  const cover = { ...figure(0, 0), page: true }
  const e = edition(6, 'text', [0, 0, 3], [cover, figure(3), figure(3, 2)])
  expect(flowSpans(e, true, budget(1.6, 'single'))).toEqual([
    { from: 0, to: 0, figuresFrom: 0, figuresTo: 1 },
    { from: 0, to: 3, figuresFrom: 1, figuresTo: 1 },
    { from: 3, to: 6, figuresFrom: 1, figuresTo: 3 },
  ])
})

it('the interlinear translation counts toward the budget', () => {
  const e = edition(4, 'x'.repeat(200))
  expect(flowSpans(e, true, 1000)).toEqual([
    { from: 0, to: 4, figuresFrom: 0, figuresTo: 0 },
  ])
  expect(flowSpans(e, true, 1000, () => 200)).toEqual([
    { from: 0, to: 2, figuresFrom: 0, figuresTo: 0 },
    { from: 2, to: 4, figuresFrom: 0, figuresTo: 0 },
  ])
})

it("counts a block's text, a line and each image set in it, and every figure", () => {
  const image = { kind: 'image' as const, start: 0, end: 0, image: 1, alt: '' }
  const e: Edition = {
    ...edition(2, 'ab', undefined, [figure(1)]),
    blocks: [block('ab'), { ...block('c'), marks: [image] }],
  }
  const cost = 2 + BLOCK_UNITS + FIGURE_UNITS + 1 + BLOCK_UNITS + FIGURE_UNITS
  expect(flowSpans(e, true, cost)).toEqual([
    { from: 0, to: 2, figuresFrom: 0, figuresTo: 1 },
  ])
  expect(flowSpans(e, true, cost - 1)).toEqual([
    { from: 0, to: 1, figuresFrom: 0, figuresTo: 0 },
    { from: 1, to: 2, figuresFrom: 0, figuresTo: 1 },
  ])
})

it("a compared flow starts at the row holding a file's first block", () => {
  const rows: [number, number][][] = [
    [
      [0, 2],
      [0, 1],
    ],
    [
      [2, 3],
      [1, 3],
    ],
    [
      [3, 5],
      [3, 4],
    ],
    [
      [5, 6],
      [4, 6],
    ],
  ]
  const read = edition(6, 'text', [0, 4])
  expect(rowStarts(rows, read, () => 1, true, 1000)).toEqual([0, 2])
  expect(rowStarts(rows, read, () => 1, false, 1000)).toEqual([0])
  expect(
    rowStarts(rows, read, (row) => (row === 0 ? 1000 : 1), true, 1000),
  ).toEqual([0, 1, 2])
})

it("a long compared file is cut before a row opening with a heading in the budget's back half", () => {
  const rows: [number, number][][] = [[[0, 2]], [[2, 4]], [[4, 6]], [[6, 8]]]
  const headed = (at: number): Edition => {
    const read = edition(8, 'text', [0])
    read.blocks[at] = { ...read.blocks[at], heading: true }
    return read
  }
  expect(rowStarts(rows, headed(4), () => 300, true, 1000)).toEqual([0, 2])
  expect(rowStarts(rows, headed(5), () => 300, true, 1000)).toEqual([0, 3])
})
