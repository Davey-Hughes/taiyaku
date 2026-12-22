import type { Narrow, Tile } from '../../src/library'
import { SeriesGrid } from '../../src/SeriesGrid'
import { useGridPanel } from '../../src/volumeTile'

/** `SeriesGrid` with its books' panel state held beside it, as Library holds it. */
export function GridWithPanel({
  tiles,
  narrow,
}: {
  tiles: readonly Tile[]
  narrow?: Narrow
}) {
  const state = useGridPanel({ tiles, narrow })
  return <SeriesGrid tiles={tiles} narrow={narrow} state={state} />
}
