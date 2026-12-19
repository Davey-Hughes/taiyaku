import type { Tile } from '../../src/library'
import { SeriesGrid } from '../../src/SeriesGrid'
import { useGridPanel } from '../../src/volumeTile'

/** `SeriesGrid` with its books' panel state held beside it, as Library holds it. */
export function GridWithPanel({
  tiles,
  library,
}: {
  tiles: readonly Tile[]
  library?: number
}) {
  const state = useGridPanel({ tiles, library })
  return <SeriesGrid tiles={tiles} library={library} state={state} />
}
