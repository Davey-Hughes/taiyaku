import { type BrowsePrefs, keepsApart } from './browseModule'
import { coverKeyOfTile, type Tile } from './library'

export type CoverKey = `book:${number}` | `series:${number}`
export type MarkAction = 'read' | 'unread'
export type CoverList = 'continue' | 'grid' | 'volumes'
export type Selection = {
  keys: ReadonlySet<CoverKey>
  anchor?: { list: CoverList; key: CoverKey }
}

/** Grid sections in drawing order, with the input order within each part. */
export function gridParts(tiles: readonly Tile[], prefs: BrowsePrefs) {
  if (!keepsApart(prefs)) return [{ name: undefined, tiles, from: 0 }]
  const series = tiles.filter((tile) => tile.kind === 'series')
  return [
    { name: 'Series', tiles: series, from: 0 },
    {
      name: 'Books',
      tiles: tiles.filter((tile) => tile.kind === 'book'),
      from: series.length,
    },
  ]
}

/** The visible grid or search hits, with Series and Books forming one range. */
export function drawnGridOrder(
  tiles: readonly Tile[],
  prefs: BrowsePrefs,
): CoverKey[] {
  return gridParts(tiles, prefs).flatMap((part) =>
    part.tiles.map(coverKeyOfTile),
  )
}

export function toggle(
  selection: Selection,
  list: CoverList,
  order: readonly CoverKey[],
  key: CoverKey,
  shift: boolean,
): Selection {
  const keys = new Set(selection.keys)
  const anchor = { list, key }
  if (shift && selection.anchor?.list === list) {
    const from = order.indexOf(selection.anchor.key)
    const to = order.indexOf(key)
    if (from !== -1 && to !== -1) {
      const range = order.slice(Math.min(from, to), Math.max(from, to) + 1)
      for (const cover of range) keys.add(cover)
      return { keys, anchor }
    }
  }
  if (!keys.delete(key)) keys.add(key)
  return { keys, anchor }
}
