import { memo, useId, useRef } from 'react'
import { Link } from 'react-router'
import { coverSizeOf, useBrowsePrefs } from './browseModule'
import { editionCount, seriesCaption } from './browseTerminology'
import { Cover } from './Cover'
import { type CoverKey, gridParts } from './coverSelection'
import { CoverToggle } from './CoverSelect'
import {
  coverKeyOfTile,
  firstScreenCovers,
  type Narrow,
  narrowedTo,
  type SeriesCard,
  type Tile,
} from './library'
import { useReseat } from './reseat'
import { useDocumentPaint } from './shell'
import type { CoverSelection } from './useCoverSelection'
import type { PanelState } from './volumePanel'
import { SeveralEditions, VolumeTile } from './VolumeTile.tsx'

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
  narrow,
  state,
  firstScreen,
  selection,
}: {
  /** In the order drawn, in one list or, kept apart, in two. */
  tiles: readonly Tile[]
  /**
   * The library or group the tiles are drawn for. A series can hold works
   * under several libraries' directories, so its page is opened with the
   * same `?library=` or `?group=` to count what the tile counted (spec §3.6).
   */
  narrow?: Narrow
  /**
   * The books' panel state, `useGridPanel`'s for these tiles: its caller's,
   * as Library draws this grid anew at a search and a load.
   */
  state: PanelState
  /** The caller's eager cover budget when it already accounts for the viewport. */
  firstScreen?: number
  selection?: CoverSelection
}) {
  const prefs = useBrowsePrefs()
  const documentPaint = useDocumentPaint()
  const grid =
    firstScreen ??
    (documentPaint
      ? 1
      : firstScreenCovers(
          coverSizeOf(prefs),
          window.innerWidth,
          window.innerHeight,
        ).grid)
  const parts = gridParts(tiles, prefs)
  const id = useId()
  const drawn = {
    firstScreen: grid,
    narrow,
    state,
    selection,
    order: parts.flatMap((part) => part.tiles.map(coverKeyOfTile)),
  }
  if (parts[0].name === undefined)
    return <TileList tiles={tiles} from={0} {...drawn} />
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
  narrow,
  state,
  selection,
  order,
}: {
  tiles: readonly Tile[]
  from: number
  firstScreen: number
  narrow: Narrow | undefined
  state: PanelState
  selection?: CoverSelection
  order: readonly CoverKey[]
}) {
  const { alwaysShowAligned, showFullGridTitles, readingProgress } =
    useBrowsePrefs()
  const list = useRef<HTMLUListElement>(null)
  useReseat(list, true)
  return (
    <ul
      ref={list}
      className="grid"
      data-aligned={alwaysShowAligned ? 'always' : undefined}
      data-full-titles={showFullGridTitles ? '' : undefined}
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
              narrow={narrow}
              meta={editionCount(w.editions.length)}
              selection={selection}
              selectionList="grid"
              order={order}
            />
          )
        }
        const s = t.series
        return (
          <li key={`series:${s.id}`}>
            <div className="tile-body">
              <SeriesFace
                s={s}
                eager={eager}
                to={
                  selection?.on
                    ? undefined
                    : narrowedTo(`/series/${s.id}`, narrow)
                }
                readingProgress={readingProgress}
              />
              {selection && (
                <CoverToggle
                  selection={selection}
                  list="grid"
                  order={order}
                  cover={coverKeyOfTile(t)}
                  title={s.title}
                />
              )}
            </div>
          </li>
        )
      })}
    </ul>
  )
}

/**
 * A series tile's stack of covers, title and count, in a link to its page
 * or, with no `to`, in a box that offers none. Memoised as `VolumeTile.tsx`'s
 * `TileFace` is, and for its reason: the list is drawn again at every cover
 * ticked and every panel opened, and nothing here changes then. `to` is the
 * address, not the narrowing, which is a new object at each drawing of the
 * page.
 */
const SeriesFace = memo(function SeriesFace({
  s,
  eager,
  to,
  readingProgress,
}: {
  s: SeriesCard
  eager: boolean
  /** The series page's address; none while Select mode is on. */
  to: string | undefined
  readingProgress: boolean
}) {
  const content = (
    <>
      <span className="cover-box cover-stack">
        <Cover src={s.cover} title={s.title} author={s.author} eager={eager} />
        {s.aligned > 0 ? (
          <span className="aligned">⇄ {s.aligned}</span>
        ) : (
          s.editions > s.works && (
            <SeveralEditions title="has works in several editions" />
          )
        )}
      </span>
      <span className="title">{s.title}</span>
      <span className="meta">
        {seriesCaption(s.works, s.finished ?? 0, readingProgress)}
      </span>
    </>
  )
  return to === undefined ? (
    <span className="cover-static">{content}</span>
  ) : (
    <Link to={to}>{content}</Link>
  )
})
