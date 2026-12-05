import { useId, useMemo, useRef } from 'react'
import { Link } from 'react-router'
import { coverSizeOf, keepsApart, useBrowsePrefs } from './browseModule'
import { Cover } from './Cover'
import {
  firstScreenCovers,
  narrowedTo,
  type Tile,
  type WorkCard,
} from './library'
import { useReseat } from './reseat'
import { type PanelState, useVolumePanel } from './volumePanel'
import { followTile, tileFocusTarget } from './volumeTile'
import { SeveralEditions, VolumeTile } from './VolumeTile'

/** "42 volumes", "1 volume": a series' `works`, as its tile says it. */
function volumeCount(works: number): string {
  return works === 1 ? '1 volume' : `${works} volumes`
}

/** "Book", or "2 editions": the editions of a book this caller sees. */
function editionCount(w: WorkCard): string {
  return w.editions.length > 1 ? `${w.editions.length} editions` : 'Book'
}

/**
 * The library's tiles: a series as a stack of covers, and a work in no
 * series (a book) as a series page draws a volume, with its panel.
 *
 * **One component because the Library view draws the same thing twice**, its
 * grid and its search hits, each as tiles from `tilesOf`: two copies would
 * be two places for a tile's marks to end up in different positions. A book
 * is drawn by `VolumeTile`, as a series page's volume is, so its cover, `i`,
 * panel and ↓ are a volume's.
 */
export function SeriesGrid({
  tiles,
  library,
}: {
  /** In the order drawn, in one list or, kept apart, in two. */
  tiles: readonly Tile[]
  /**
   * The library the tiles are drawn for. A series can hold works under
   * several libraries' directories, so its page is opened with `?library=`
   * to count what the tile counted (spec §3.6).
   */
  library?: number
}) {
  const prefs = useBrowsePrefs()
  const { panel, alwaysShowAligned } = prefs
  const { grid } = firstScreenCovers(
    coverSizeOf(prefs),
    window.innerWidth,
    window.innerHeight,
  )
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
  const volumePanel = useVolumePanel({
    mode: panel,
    works: books,
    follow: followTile,
    laidFor,
    backTo: (tile) => tileFocusTarget(panel, tile),
  })
  const id = useId()
  const drawn = {
    firstScreen: grid,
    library,
    state: volumePanel,
    alwaysShowAligned,
  }
  if (!apart) return <TileList tiles={tiles} from={0} {...drawn} />
  const series = tiles.filter((t) => t.kind === 'series')
  const parts = [
    { name: 'Series', tiles: series, from: 0 },
    {
      name: 'Books',
      tiles: tiles.filter((t) => t.kind === 'book'),
      from: series.length,
    },
  ]
  // One box round both lists: kept apart they are still one page of tiles,
  // and a pointer or focus in either shows the marks in both (`library.css`).
  return (
    <div className="grid-apart">
      {parts
        .filter((part) => part.tiles.length > 0)
        .map((part) => (
          <section
            key={part.name}
            className="grid-section"
            aria-labelledby={`${id}-${part.name}`}
          >
            <h2 id={`${id}-${part.name}`}>{part.name}</h2>
            <TileList tiles={part.tiles} from={part.from} {...drawn} />
          </section>
        ))}
    </div>
  )
}

/**
 * One list of tiles, which glides to its new columns on its own. `from` is
 * how many tiles are drawn before it, so the first screen's covers are
 * counted across both lists.
 */
function TileList({
  tiles,
  from,
  firstScreen,
  library,
  state,
  alwaysShowAligned,
}: {
  tiles: readonly Tile[]
  from: number
  firstScreen: number
  library: number | undefined
  state: PanelState
  /** View's choice, shared with the series page: the marks stay shown. */
  alwaysShowAligned: boolean
}) {
  const list = useRef<HTMLUListElement>(null)
  useReseat(list, true)
  return (
    <ul
      ref={list}
      className="grid"
      data-aligned={alwaysShowAligned ? 'always' : undefined}
    >
      {tiles.map((t, i) => {
        const eager = from + i < firstScreen
        // Keyed by kind too: a series' id and a book's slug can be the same
        // text.
        if (t.kind === 'book') {
          const w = t.work
          return (
            <VolumeTile
              key={`book:${w.slug}`}
              w={w}
              // The edition its reader opens, as a Continue card's cover is;
              // an `opens` this caller cannot see names none here.
              shown={w.editions.find((e) => e.key === w.opens) ?? w.editions[0]}
              eager={eager}
              state={state}
              meta={editionCount(w)}
            />
          )
        }
        const s = t.series
        return (
          <li key={`series:${s.id}`}>
            <Link to={narrowedTo(`/series/${s.id}`, library)}>
              <span className="cover-box cover-stack">
                <Cover src={s.cover} title={s.title} eager={eager} />
                {s.aligned > 0 ? (
                  <span className="aligned">⇄ {s.aligned}</span>
                ) : (
                  s.editions > s.works && (
                    <SeveralEditions title="has works in several editions" />
                  )
                )}
              </span>
              <span className="title">{s.title}</span>
              <span className="meta">{volumeCount(s.works)}</span>
            </Link>
          </li>
        )
      })}
    </ul>
  )
}
