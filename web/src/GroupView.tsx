import { type CSSProperties, type ReactElement, useState } from 'react'
import type { Cohort } from './cohort'
import type { DecodeQueue } from './decode'
import type { Direction } from './modules/direction'
import { seamStyle, type ArtworkHug, type FitPrefs } from './modules/fit'
import type { PageMatch } from './pageMatch/draw'
import { type Cells, cellsFor, type Group, type Mode } from './pairing'
import { PageView } from './PageView'
import { stripShape } from './stripImages'

/**
 * One group, drawn — the whole of what the page area puts inside `Viewport`,
 * in every mode.
 *
 * **The reconciliation invariant this component exists to hold.** Changing the
 * *element type* at this position forces React to unmount the outgoing subtree
 * and mount a fresh one, and a freshly mounted `PageView` has nothing decoded,
 * gate or no gate — see `cellsFor`'s own doc. So the two cells of `two` mode
 * are always both present, whether the group is an ordinary pair, a joined
 * spread or a solo slot: the same wrapping `<div>` and the same two child
 * `<PageView>`s on every render, with only their `src` and layout props
 * changing. `GroupView.test.tsx`'s first test is the detector for that,
 * asserting on `<img>` node identity across a wide → paired change.
 *
 * **The two cells are laid out by what they draw, not by the group turned to.**
 * State moves on the keypress and the pictures wait for their decode, so a
 * layout taken from the target would squeeze the outgoing page, or leave half
 * the area empty, until the incoming one came. `TwoCells` keeps the layout each
 * picture was asked for with, and both change in the commit that draws it.
 */
export interface GroupViewProps {
  group: Group
  mode: Mode
  /** The viewed edition's direction, override included — `cellsFor`'s. */
  reading: Direction
  src: (slot: number) => string
  alt: (slot: number) => string
  observeEnd?: boolean
  eager?: boolean
  /**
   * Which edge a slot's artwork is pulled to, asked rather than computed here
   * so the page this draws and the geometry that measures it cannot disagree.
   */
  hug: (group: Group, slot: number) => ArtworkHug
  buffered: boolean
  decodeQueue: DecodeQueue
  cohort: Cohort
  fit: FitPrefs
  /** `PageView.onShown`, by cell, for whatever follows what is on screen. */
  onShown: (cell: 'first' | 'second', src: string | undefined) => void
  /**
   * The read page the one slot's page is lined up with (`PageView`'s
   * `match`). The two-page branch takes none: page matching draws only One
   * page and Compare editions.
   */
  match?: PageMatch
}

/** How a group's two cells stand: which is wide or hidden, and the edge each page is pulled to. */
interface Layout {
  cells: Cells
  hug: { first: ArtworkHug; second: ArtworkHug }
}

/** Whether both cells draw the pages `asked` for. */
function draws(drawn: Drawn, asked: { first: string; second: string }) {
  return drawn.first === asked.first && drawn.second === asked.second
}

function sameLayout(a: Layout | undefined, b: Layout): boolean {
  return (
    a?.cells.wide === b.cells.wide &&
    a.cells.hidden === b.cells.hidden &&
    a.hug.first === b.hug.first &&
    a.hug.second === b.hug.second
  )
}

/** What each cell draws, and the layout of the last group both of them drew. */
interface Drawn {
  first?: string
  second?: string
  layout?: Layout
}

export function GroupView({
  mode,
  match,
  ...props
}: GroupViewProps): ReactElement {
  if (mode !== 'two') {
    const {
      group,
      src,
      alt,
      observeEnd,
      eager,
      hug,
      buffered,
      decodeQueue,
      cohort,
      fit,
    } = props
    // Single and scroll mode put one slot per group, or — for a joined
    // spread — both halves in one group drawn as a single wide page; see
    // `pairing.ts`'s `groups` doc. Always a bare `PageView` here, in every
    // mode and every group shape, which keeps this position's element type
    // stable across every turn.
    const [slot] = group.slots
    return (
      <PageView
        src={src(slot)}
        alt={alt(slot)}
        endCell={observeEnd}
        eager={eager}
        hug={hug(group, slot)}
        buffered={buffered}
        decodeQueue={decodeQueue}
        cohort={cohort}
        fit={fit}
        match={match}
        reserve={mode === 'scroll' ? stripShape(group.spread) : undefined}
      />
    )
  }
  return <TwoCells {...props} />
}

/**
 * A component of its own so its record starts empty wherever two-page mode is
 * entered: a cell just mounted draws its target or nothing, and either way the
 * target's layout is the right one.
 */
function TwoCells({
  group,
  reading,
  src,
  alt,
  observeEnd,
  eager,
  hug,
  buffered,
  decodeQueue,
  cohort,
  fit,
  onShown,
}: Omit<GroupViewProps, 'mode' | 'match'>): ReactElement {
  // Two fixed cells, always both present, whether `group` is an ordinary
  // pair, a joined spread, or a solo slot with no partner — see
  // `pairing.ts`'s `cellsFor` doc for the full mechanism. Branching the same
  // way the `mode !== 'two'` case above does — a bare `<PageView>` for a
  // spread/solo group, a `<div>` wrapping two for a pair — would flip the
  // element *type* React sees at this position on exactly the turns that
  // matter (entering or leaving a joined spread), forcing a remount that
  // throws away `decode.ts`'s whole gate: a freshly-mounted `PageView` has
  // nothing decoded, gate or no gate. Rendering the same wrapping `<div>` and
  // the same two child `<PageView>`s on every render, and only ever changing
  // their `src`/layout props, lets React reconcile by position instead — see
  // the project notes' two-page flicker measurement.
  const cells = cellsFor(group, reading)
  const { first, second } = cells
  const asked = { first: src(first), second: src(second) }
  const target: Layout = {
    cells,
    hug: { first: hug(group, first), second: hug(group, second) },
  }
  const [drawn, setDrawn] = useState<Drawn>({})
  // The target's layout, once both cells draw its pages: where its last page
  // was asked for with another group, and where the layout changed under the
  // same pages, as a lone page's does when the reading direction is flipped.
  if (draws(drawn, asked) && !sameLayout(drawn.layout, target)) {
    setDrawn({ ...drawn, layout: target })
  }
  const layout = (buffered && drawn.layout) || target
  // Pages of two groups, as `b` pressed mid-turn can leave for a while: a
  // layout for one page would hide or cover one of them.
  const mixed =
    buffered && drawn.layout?.cells.alone && drawn.first !== drawn.second
  const { wide, hidden } = mixed
    ? { wide: false, hidden: undefined }
    : layout.cells
  const report = (cell: 'first' | 'second') => (shown: string | undefined) => {
    setDrawn((was) => {
      if (was[cell] === shown) return was
      const now = { ...was, [cell]: shown }
      // A layout is for both its pages. Taken with one of them, it could hide
      // the cell that has the page asked for beside one still being left.
      return draws(now, asked) ? { ...now, layout: target } : now
    })
    onShown(cell, shown)
  }
  const alone = hidden !== undefined
  const firstHidden = !wide && hidden === 'first'
  const secondHidden = !wide && hidden === 'second'
  const cellStyle = (
    cell: 'first' | 'second',
    cellHidden: boolean,
  ): CSSProperties => ({
    flex: 1,
    minWidth: 0,
    height: '100%',
    // Keeps its half-width box while `alone` so a solo turn does not flex the
    // visible cell to full width, and omits seam padding where no seam exists.
    ...(cellHidden
      ? { visibility: 'hidden' }
      : alone
        ? {}
        : seamStyle(fit, cell)),
  })
  return (
    <div style={{ display: 'flex', width: '100%', height: '100%' }}>
      <div
        style={cellStyle('first', firstHidden)}
        aria-hidden={firstHidden || undefined}
      >
        <PageView
          src={asked.first}
          alt={alt(first)}
          endCell={observeEnd && cells.hidden !== 'first'}
          eager={eager}
          buffered={buffered}
          decodeQueue={decodeQueue}
          cohort={cohort}
          holdFirst={!cells.alone}
          onShown={report('first')}
          fit={fit}
          hug={layout.hug.first}
        />
      </div>
      {/*
        Collapsed to zero width and hidden, not unmounted, when `wide`: a
        spread or solo group has only one real image to show, but keeping
        both cells' `PageView`s mounted — with `cellsFor`'s mirrored `src`,
        the same URL the visible cell is already fetching, a harmless
        duplicate request for a cell nothing paints — is what lets both stay
        decode-gated too. The moment pairing resumes and the hidden cell
        becomes the visible half of a real pair, its `src` prop changing is
        a plain update on a surviving instance, the ordinary case
        `decode.ts` already handles, not a fresh mount with nothing
        decoded yet.

        `PageView`'s decode gate is per instance, so each cell would run
        `presentWhenDecoded` independently and an ordinary pair's two halves
        would present at different times — one new half beside one old half
        for as long as the slower of the two took to decode. Both cells
        present through one cohort (`cohort.ts`) instead, which holds the
        first decode that settles until the other has settled too, so a turn
        changes both halves in one frame. The faster half's wait is
        genuinely paid — and it is paid anyway, by the half the reader is
        still looking at.
      */}
      <div
        style={
          wide
            ? // A joined spread: collapse this cell so the one image spans the
              // whole group, which is the only way to draw a page that really
              // is twice as wide.
              {
                flex: '0 0 0',
                width: 0,
                minWidth: 0,
                height: '100%',
                overflow: 'hidden',
              }
            : cellStyle('second', secondHidden)
        }
        aria-hidden={(wide ? alone : secondHidden) || undefined}
      >
        <PageView
          src={asked.second}
          alt={alt(second)}
          endCell={observeEnd && cells.hidden !== 'second'}
          eager={eager}
          buffered={buffered}
          decodeQueue={decodeQueue}
          cohort={cohort}
          holdFirst={!cells.alone}
          onShown={report('second')}
          fit={fit}
          hug={layout.hug.second}
        />
      </div>
    </div>
  )
}
