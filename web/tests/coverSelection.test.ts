import { expect, it } from 'vitest'
import { browseModule } from '../src/browseModule'
import {
  type CoverKey,
  drawnGridOrder,
  type Selection,
  toggle,
} from '../src/coverSelection'
import { tileMatchesChip, tilesOf } from '../src/library'

const seriesCard = (id: number, unread: number) => ({
  id,
  title: `Series ${id}`,
  works: 1,
  editions: 1,
  aligned: 0,
  added: id,
  unread,
  cover: null,
})

const bookCard = (id: number) => ({
  id,
  slug: `book-${id}`,
  title: `Book ${id}`,
  volume: null,
  aligned: false,
  pages: 0,
  editions: [],
  opens: '',
  unread: true,
})

it('selects the inclusive range in drawn order in either direction', () => {
  const [first, second, third, fourth] = tilesOf({
    series: [seriesCard(1, 1), seriesCard(2, 0)],
    unfiled: [bookCard(3), bookCard(4)],
  })
  const tiles = [first, third, second, fourth]
  const together = browseModule.defaults
  const apart = { ...together, seriesAndBooks: 'apart' } as const
  const cases: { order: readonly CoverKey[]; expected: CoverKey[] }[] = [
    {
      order: drawnGridOrder(tiles, together),
      expected: ['series:1', 'book:3', 'book:4'],
    },
    {
      order: drawnGridOrder(tiles, apart),
      expected: ['series:1', 'series:2', 'book:3', 'book:4'],
    },
    {
      order: drawnGridOrder(
        tiles.filter((tile) => tileMatchesChip(tile, 'unread')),
        apart,
      ),
      expected: ['series:1', 'book:3', 'book:4'],
    },
  ]
  for (const { order, expected } of cases) {
    const start = toggle({ keys: new Set() }, 'grid', order, 'book:4', false)
    const forward = toggle(start, 'grid', order, 'series:1', false)
    const backward = toggle(start, 'grid', order, 'book:3', false)
    expect(toggle(forward, 'grid', order, 'book:3', true).keys).toEqual(
      new Set(expected),
    )
    expect(toggle(backward, 'grid', order, 'series:1', true).keys).toEqual(
      new Set(expected),
    )
    expect(start.keys).toEqual(new Set(['book:4']))
  }
})

it('toggles only the destination across lists or when the anchor vanishes', () => {
  const order = ['book:7', 'book:8', 'book:9'] as const
  const continuing = toggle(
    { keys: new Set() },
    'continue',
    order,
    'book:7',
    false,
  )
  const grid = toggle(continuing, 'grid', order, 'book:9', true)
  expect(grid.keys).toEqual(new Set(['book:7', 'book:9']))
  expect(toggle(grid, 'grid', ['book:7', 'book:8'], 'book:7', true)).toEqual({
    keys: new Set(['book:9']),
    anchor: { list: 'grid', key: 'book:7' },
  })
})

it('uses the last toggled key as the next anchor even when deselected', () => {
  const order = ['book:1', 'book:2', 'book:3', 'book:4'] as const
  let selection: Selection = { keys: new Set() }
  selection = toggle(selection, 'volumes', order, 'book:1', false)
  selection = toggle(selection, 'volumes', order, 'book:3', true)
  selection = toggle(selection, 'volumes', order, 'book:4', true)
  expect(selection.anchor).toEqual({ list: 'volumes', key: 'book:4' })
  selection = toggle(selection, 'volumes', order, 'book:3', false)
  expect(selection.keys).toEqual(new Set(['book:1', 'book:2', 'book:4']))
  expect(toggle(selection, 'volumes', order, 'book:4', true).keys).toEqual(
    new Set(order),
  )
})

it('one work in two places counts once', () => {
  const continuing = ['book:7'] as const
  const grid = ['book:7', 'series:7'] as const
  let selection = toggle({ keys: new Set() }, 'grid', grid, 'series:7', false)
  selection = toggle(selection, 'continue', continuing, 'book:7', false)
  expect(continuing.filter((key) => selection.keys.has(key))).toEqual([
    'book:7',
  ])
  expect(grid.filter((key) => selection.keys.has(key))).toEqual([
    'book:7',
    'series:7',
  ])
  expect(selection.keys.size).toBe(2)
  selection = toggle(selection, 'grid', grid, 'book:7', false)
  expect(continuing.filter((key) => selection.keys.has(key))).toEqual([])
  expect(grid.filter((key) => selection.keys.has(key))).toEqual(['series:7'])
})
