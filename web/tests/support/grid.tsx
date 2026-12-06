import { vi } from 'vitest'
import type { Tile } from '../../src/library'
import { SeriesGrid } from '../../src/SeriesGrid'
import { useGridPanel } from '../../src/volumeTile'

/**
 * The `onLateRefusal` of a test that passes none, as `useGridPanel` asks for
 * one: a test landing a refusal once its panel has closed passes its own to
 * read it.
 */
const lateRefusal = vi.fn<(sentence: string) => void>()

/** `SeriesGrid` with its books' panel state held beside it, as Library holds it. */
export function GridWithPanel({
  tiles,
  library,
  onLateRefusal = lateRefusal,
}: {
  tiles: readonly Tile[]
  library?: number
  onLateRefusal?: (sentence: string) => void
}) {
  const state = useGridPanel({ tiles, library, onLateRefusal })
  return <SeriesGrid tiles={tiles} library={library} state={state} />
}
