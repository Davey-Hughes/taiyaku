/**
 * A volume's tile in a grid of covers, with its `i` or corner ↓ and the
 * panel it opens (O283). A file of its own so that every grid that draws a
 * volume draws this one tile and its one panel.
 */
import { memo } from 'react'
import { useBrowsePrefs } from './browseModule'
import { Cover } from './Cover'
import type { CoverKey, CoverList } from './coverSelection'
import { CoverToggle } from './CoverSelect'
import { useGate } from './gate'
import {
  type EditionCard,
  editionDownload,
  unreadable,
  type WorkCard,
} from './library'
import { ReadLine } from './ReadLine'
import type { CoverSelection } from './useCoverSelection'
import type { PanelState } from './volumePanel'
import { VolumePanel } from './VolumePanel.tsx'
import { VolumeReaderLink } from './VolumeReaderLink'

/**
 * The cover, and the marks on it — the part of a grid tile shared by
 * a readable volume (inside a `<Link>`) and an unreadable one (inside a plain
 * `<span>`, below). Factored out rather than written twice: a copy in each
 * branch would drift. With no `shown`, the volume lacks the chosen edition and
 * is drawn dimmed, over the cover of the edition it leads with.
 *
 * A part-read volume's line (O132) is drawn with Reading progress on, and only
 * over the edition that opens: the place is in that edition, and says nothing
 * of another.
 */
function VolumeCover({
  w,
  shown,
  eager,
  counted,
}: {
  w: WorkCard
  shown: EditionCard | undefined
  eager: boolean
  /** Whether the editions mark says how many: not where a meta line does. */
  counted: boolean
}) {
  const { readingProgress } = useBrowsePrefs()
  const edition = shown ?? w.editions[0]
  const place = readingProgress && shown?.key === w.opens ? w.place : undefined
  return (
    <span className="cover-box">
      <Cover
        src={edition?.cover ?? null}
        title={w.title}
        author={edition?.author ?? w.author}
        eager={eager}
      />
      {place && <ReadLine percent={place.percent} spoken />}
      {/* One mark in one place: an alignment joins two editions, so ⇄
          already says there are several. */}
      {w.aligned ? (
        <span className="aligned" title="has an aligned edition">
          ⇄
        </span>
      ) : (
        w.editions.length > 1 && (
          <SeveralEditions
            title={`${w.editions.length} editions`}
            count={counted ? w.editions.length : undefined}
          />
        )
      )}
    </span>
  )
}

/**
 * The mark for several editions: the icon, with a count where one is given.
 * The count is hidden from the accessible tree so the title speaks for it.
 */
export function SeveralEditions({
  title,
  count,
}: {
  title: string
  count?: number
}) {
  return (
    <span className="multi-edition" title={title}>
      <span className="sheets" />
      {count !== undefined && <span aria-hidden="true"> {count}</span>}
    </span>
  )
}

/**
 * A tile's cover, title and caption, in a link to the reader or, with its
 * files gone or Select mode on, in a box that offers none. Memoised, and
 * handed none of the panel's or the selection's state but what changes it:
 * both are new objects at each drawing of the page, and a cover ticked or a
 * tile pointed at draws the page again, so every tile is drawn with it. The
 * tile's own box, marks and toggle are cheap to draw; the cover and the
 * reader link are not, and neither changes then.
 */
const TileFace = memo(function TileFace({
  w,
  shown,
  eager,
  meta,
  selectOn,
  selecting,
}: {
  w: WorkCard
  shown: EditionCard | undefined
  eager: boolean
  meta: string | undefined
  /** Select mode as the page draws it, entered or entering: no link. */
  selectOn: boolean
  selecting: boolean
}) {
  const { panel } = useBrowsePrefs()
  const warning = (
    <span className="unreadable">files missing — cannot be opened</span>
  )
  const lost = unreadable(w)
  const cover = (
    <VolumeCover
      w={w}
      shown={shown}
      eager={eager}
      counted={meta === undefined}
    />
  )
  const caption = (
    <>
      <span className="title">{w.title}</span>
      {meta !== undefined &&
        (lost ? (
          <span className="tile-count">
            <span className="meta">{meta}</span> {warning}
          </span>
        ) : (
          <span className="meta">{meta}</span>
        ))}
      {lost && meta === undefined && <> {warning}</>}
    </>
  )
  return lost || selectOn ? (
    // **O62 — the link is the treatment, not a badge.** This is the
    // grid, the *default* layout (`browseModule.defaults.layout` is
    // `'grid'`), so the guard `Series.tsx`'s `Table` carries has to be
    // applied here too. Same rule as its cell: a work whose members are
    // gone must not offer a link that fails at the first page, and the
    // volume keeps its name — withholding that too would read as a
    // library that has lost the work rather than one that cannot open it.
    <span
      className={lost ? 'tile-unreadable' : 'cover-static'}
      tabIndex={!selecting && panel === 'on-select' ? -1 : undefined}
    >
      {cover}
      {caption}
    </span>
  ) : (
    <VolumeReaderLink work={w}>
      {cover}
      {caption}
    </VolumeReaderLink>
  )
})

/**
 * One volume's tile: its cover and title, in a link to the reader or, with
 * its files gone, in a box that offers none; its `i` or corner ↓; and its
 * panel while `state` has it open.
 */
export function VolumeTile({
  w,
  shown,
  eager,
  state,
  meta,
  selection,
  selectionList = 'volumes',
  order = [],
}: {
  w: WorkCard
  /** The edition drawn; `undefined` where the volume lacks the one chosen. */
  shown: EditionCard | undefined
  eager: boolean
  state: PanelState
  /** A line under the title, as a series tile's count is. */
  meta?: string
  selection?: CoverSelection
  selectionList?: CoverList
  order?: readonly CoverKey[]
}) {
  const { panel } = useBrowsePrefs()
  const selecting = selection?.active === true
  const mayDownload = useGate()?.who.can_download === true
  // One download per tile (O283): at the foot of the open panel
  // where the tile has `i`, and otherwise on the cover's corner
  // in `i`'s place, so a reader with the panel off keeps one.
  // An `on-select` panel does not repeat it.
  const download = mayDownload && shown && shown.missing === 0 && (
    // Outside the tile's link wherever it is placed: a nested
    // anchor is invalid HTML, and browsers reparent it.
    // `shown.missing === 0` asks of the edition this tile
    // shows, which can be the broken one of a readable volume,
    // and files not on disk are not offered. `download` is
    // bare: the server's `Content-Disposition` carries an
    // ASCII `filename=` and an RFC 6266 `filename*=`, which a
    // value here would override with a guess.
    <a
      className="get"
      href={editionDownload(w.slug, shown.key)}
      download
      aria-label={`download ${w.title} — ${shown.label}`}
    >
      {panel === 'button' ? '↓ Download' : '↓'}
    </a>
  )
  // **`onFocusCapture`, plus `onMouseEnter`.** Hover and focus
  // both, because "select" with a mouse and "select" with a
  // keyboard are the same intent and only one of them is a click;
  // a click still navigates, since nothing here calls
  // `preventDefault`. Capture rather than bubble: React maps
  // either to the bubbling native `focusin`, so the two are
  // interchangeable here — this `<li>` sits on that event's path
  // regardless of phase. Capture is kept anyway because it is the
  // phase a later bubble-phase `stopPropagation` — added to some
  // interactive child the panel grows — cannot defeat; that is a
  // guard against a bug that does not exist yet, not a
  // description of one that does.
  return (
    <li
      ref={!selecting && state.open === w.slug ? state.tile : undefined}
      className={shown ? undefined : 'without'}
      onFocusCapture={
        !selecting && panel === 'on-select'
          ? (event) => {
              if (!event.target.matches('.cover-dot')) state.focused(w.slug)
            }
          : undefined
      }
      onMouseEnter={
        !selecting && panel === 'on-select'
          ? () => {
              state.pointed(w.slug)
            }
          : undefined
      }
    >
      {/* Everything the tile draws but its panel, as the one
          element a glide moves (`reseat.ts`): the tile stays
          where layout puts it, for the browser to hold the page
          by. The open panel stays out of it, under the tile's
          laid box and above every cover. */}
      <div className="tile-body">
        <TileFace
          w={w}
          shown={shown}
          eager={eager}
          meta={meta}
          selectOn={selection?.on === true}
          selecting={selecting}
        />
        {!selecting && panel !== 'button' && download}
        {!selecting && panel === 'button' && (
          <button
            type="button"
            className="panel-open"
            aria-expanded={state.open === w.slug}
            aria-label={`details for ${w.title}`}
            onClick={(event) => {
              state.toggle(w.slug, event.currentTarget)
            }}
          >
            i
          </button>
        )}
        {selection && (
          <CoverToggle
            selection={selection}
            list={selectionList}
            order={order}
            cover={`book:${w.id}`}
            title={w.title}
          />
        )}
      </div>
      {!selecting && state.open === w.slug && (
        // The drawn panel, placed absolutely by `library.css`
        // under its tile and over the rows below, so nothing
        // moves as it opens; `followTile` sets its left and
        // width. In `button` mode ↓ Download is its foot.
        <VolumePanel
          state={state}
          work={w}
          foot={panel === 'button' && download}
        />
      )}
    </li>
  )
}
