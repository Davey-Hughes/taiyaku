/**
 * What a screen hands `useVolumePanel` for a grid of `VolumeTile`s: how the
 * open panel follows its tile, and where an Escape's close sends focus.
 * Apart from `VolumeTile.tsx` because `useComponentExportOnlyModules`
 * refuses a function and a component in one, as `gate.ts` says.
 */
import type { BrowsePrefs } from './browseModule'
import { layPanel } from './tilePanel'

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
