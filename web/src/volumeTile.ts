/**
 * What a screen hands `useVolumePanel` for a grid of `VolumeTile`s: how the
 * open panel follows its tile, and where an Escape's close sends focus.
 * Apart from `VolumeTile.tsx` because `useComponentExportOnlyModules`
 * refuses a function and a component in one, as `gate.ts` says.
 */
import { useMemo } from 'react'
import { type BrowsePrefs, keepsApart, useBrowsePrefs } from './browseModule'
import type { Tile } from './library'
import { layPanel } from './tilePanel'
import {
  type PanelScreen,
  type PanelState,
  useVolumePanel,
} from './volumePanel'

/**
 * The state of the panel `SeriesGrid` opens on the books among `tiles`,
 * drawn for `library`, held by the page that draws the grid: Library draws
 * it anew at a search and a load while the page stays, and a press out, the
 * choice held behind it and a refusal landing later stay with the page.
 * `drawn`, `onLateRefusal` and `onDetailChanged` are `PanelScreen`'s, but
 * `onLateRefusal` is required here: `SeriesGrid` draws no `late` of its
 * own, so a refusal landing once its panel has closed is said only where the
 * caller says it, and a caller leaving it out would drop it unsaid.
 */
export function useGridPanel({
  tiles,
  library,
  drawn,
  onLateRefusal,
  onDetailChanged,
  coverWrites,
}: {
  tiles: readonly Tile[]
  library: number | undefined
  drawn?: unknown
  onLateRefusal: (sentence: string) => void
  onDetailChanged?: PanelScreen['onDetailChanged']
  coverWrites?: PanelScreen['coverWrites']
}): PanelState {
  const prefs = useBrowsePrefs()
  const { panel } = prefs
  // The same array until `tiles` changes: the panel reads a new one as a
  // new answer (`PanelScreen.works`).
  const books = useMemo(
    () => tiles.flatMap((t) => (t.kind === 'book' ? [t.work] : [])),
    [tiles],
  )
  const apart = keepsApart(prefs)
  // Laid again when the arrangement changes as well as the tiles: Together
  // and Apart draw other lists, so the open book's tile and panel are drawn
  // anew, unlaid.
  const laidFor = useMemo(() => [tiles, apart], [tiles, apart])
  return useVolumePanel({
    mode: panel,
    works: books,
    follow: followTile,
    laidFor,
    backTo: (tile) => tileFocusTarget(panel, tile),
    page: library,
    drawn,
    onLateRefusal,
    onDetailChanged,
    coverWrites,
  })
}

// The open panel lies over the rows below its tile (O283), laid from the
// tile's width and place and the gap its grid lays the columns apart by,
// and laid again when either's width changes. The tile's width follows
// the cover size, and in the phone layout the page area's too, as a filled
// column; beside the sidebar it is the size, so only the grid, which fills
// the area (`main` has no `max-width`), follows a window or sidebar that
// changes the area, and the gap and the tile's column follow the grid.
export function followTile(
  panel: HTMLElement,
  tile: HTMLElement,
): (() => void) | undefined {
  layPanel(panel, tile)
  // jsdom has no observer and lays nothing out to follow.
  if (typeof ResizeObserver === 'undefined') return
  const resized = new ResizeObserver(() => {
    layPanel(panel, tile)
  })
  resized.observe(tile)
  if (tile.parentElement !== null) resized.observe(tile.parentElement)
  return () => {
    resized.disconnect()
  }
}

/**
 * Where an Escape's close sends focus back to in `tile`: its `i`, or in
 * `on-select` mode, which has none, its link, its corner ↓, or the box an
 * unreadable volume is drawn in, which takes focus without being a Tab
 * stop.
 */
export function tileFocusTarget(
  mode: BrowsePrefs['panel'],
  tile: HTMLElement,
): HTMLElement | null {
  return mode === 'button'
    ? tile.querySelector<HTMLElement>(':scope > .tile-body > .panel-open')
    : (tile.querySelector<HTMLElement>(':scope > .tile-body > a:not(.get)') ??
        tile.querySelector<HTMLElement>(':scope > .tile-body > a.get') ??
        tile.querySelector<HTMLElement>(
          ':scope > .tile-body > .tile-unreadable',
        ))
}
