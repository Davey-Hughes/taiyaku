/**
 * What a screen hands `useVolumePanel` for a grid of `VolumeTile`s: how the
 * open panel follows its tile, and where an Escape's close sends focus.
 * Apart from `VolumeTile.tsx` because `useComponentExportOnlyModules`
 * refuses a function and a component in one, as `gate.ts` says.
 */
import { useMemo } from 'react'
import { type BrowsePrefs, keepsApart, useBrowsePrefs } from './browseModule'
import { type Narrow, narrowedTo, type Tile } from './library'
import { layPanel } from './tilePanel'
import {
  type PanelScreen,
  type PanelState,
  useVolumePanel,
} from './volumePanel'

/**
 * The state of the panel `SeriesGrid` opens on the books among `tiles`,
 * drawn for `narrow`, held by the page that draws the grid: Library draws
 * it anew at a search and a load while the page stays, and a press out and
 * the choice held behind it stay with the page.
 */
export function useGridPanel({
  tiles,
  narrow,
  drawn,
  onDetailChanged,
  coverWrites,
}: {
  tiles: readonly Tile[]
  narrow: Narrow | undefined
  drawn?: unknown
  onDetailChanged?: PanelScreen['onDetailChanged']
  coverWrites?: PanelScreen['coverWrites']
}): PanelState {
  const prefs = useBrowsePrefs()
  const { panel } = prefs
  const apart = keepsApart(prefs)
  // Laid again when the arrangement changes as well as the tiles: Together
  // and Apart draw other lists, so the open book's tile and panel are drawn
  // anew, unlaid.
  const laidFor = useMemo(() => [tiles, apart], [tiles, apart])
  return useVolumePanel({
    mode: panel,
    follow: followTile,
    laidFor,
    backTo: (tile) => tileFocusTarget(panel, tile),
    // The address, not the narrowing: `page` is compared by identity, and a
    // narrowing is a new object at each render of the page.
    page: narrowedTo('/', narrow),
    drawn,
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
