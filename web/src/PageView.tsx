import {
  type CSSProperties,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import { noCohort, type Cohort } from './cohort'
import { createOrdering, type Ordering } from './ordering'
import {
  presentWhenDecoded,
  unboundedDecodeQueue,
  type DecodeQueue,
  type ImageFactory,
} from './decode'
import {
  DEFAULT_HUG,
  fitModule,
  pageStyle,
  type ArtworkHug,
  type FitPrefs,
} from './modules/fit'
import type { DrawFit } from './pageMatch/cache'
import {
  correction,
  frameFor,
  gatedImage,
  naturalFor,
  noteFrame,
  type PageMatch,
  RAPID_MS,
  shapeFor,
  WAIT_CAP_MS,
} from './pageMatch/draw'
import { samePage } from './pageSize'
import { stripImageLoading } from './stripImages'
import type { Frame } from './viewport'

/**
 * One page, drawn through `fit.ts`'s `pageStyle` — what the CSS values are
 * and why lives on that function's own doc comment, not here.
 *
 * **Two different mechanisms decide how large a page is drawn, and only one of
 * them is here.** What each mechanism does:
 *
 * - **This component governs how one page sits in its own box** — the cell
 *   `App.tsx` draws it into, which in `two` mode is half the group.
 *   `pageStyle`, in `fit.ts`, is what draws the image below, and its
 *   `upscaleToFit` is the setting that raises the box's ceiling.
 * - **`Viewport` scales the group around it.** It puts a single CSS transform
 *   on a wrapper above `renderGroup`'s output, so a zoomed page is painted past
 *   its natural size with no declaration here changing — a transform scales
 *   this box along with everything else in the group, and changes nothing about
 *   layout size. That is the route by which a page exceeds 100%, and
 *   `Viewport.tsx`'s own doc is why it sits above `PageView` rather than
 *   resizing the images underneath.
 *
 * Scroll mode has neither: `App.tsx` wraps only the single and two-page branch
 * in `Viewport`, so `pageStyle`'s rule is still the whole story there.
 *
 * The letterbox around the page is background, and it is where the annotation
 * margin tabs live. **In two-page mode that letterbox is one-sided.** A
 * pair's two halves hug the seam: there is no margin left on a page's seam
 * side, so the left page's tabs are drawn in the margin *away* from the seam
 * (`Annotations.tsx`'s `tabSide`), as
 * `docs/superpowers/specs/2026-08-08-fit-seam-and-help-design.md` specifies.
 */

/**
 * `() => new Image()` — a detached, off-DOM `HTMLImageElement`. Kept out of `decode.ts` so that module stays free of every DOM reference.
 *
 * `high`, as the page on screen is: what it decodes is the page a turn lands
 * on, which goes ahead of the prefetch window's `low` images.
 */
const newImage: ImageFactory = () => {
  const image = new Image()
  image.fetchPriority = 'high'
  return image
}

/**
 * What the picture on screen is lined up by: the role it was chosen in, and the
 * measurement with both frames or nothing. It follows that picture
 * (`displayed`), not `src`, or the outgoing picture would wear the incoming
 * page's correction for a whole decode. Chosen as a picture is presented and
 * kept while it shows, so a page never moves on screen: only a new picture, a
 * change of role (see `sameRole`) or a resize redraws it, the last from the
 * kept measurement. The wait sits in the decode gate.
 */
interface Chosen {
  picture: string | undefined
  key: string | undefined
  upscale: boolean
  by?: { fit: DrawFit; anchor: Frame; drawn: Frame }
}

/**
 * Whether `kept` was chosen for this picture in this role: the same anchor
 * (`match.key`, or none) and the same Upscale to fit, which decides whether
 * the anchor's shape or its natural size counts (`choose`). Kept under the
 * other, a shape one unit high would be read as a page one pixel high.
 */
function sameRole(
  kept: Chosen,
  picture: string | undefined,
  match: PageMatch | undefined,
  upscale: boolean,
): boolean {
  return (
    kept.picture === picture &&
    kept.key === match?.key &&
    kept.upscale === upscale
  )
}

/**
 * All three or no correction: a measurement without a frame for either page
 * has no art height to scale by. Upscaled, an art height depends on the page's
 * shape alone, so any rendition of the anchor serves, or failing that the
 * shape the measurement saw; not upscaled, the natural size counts, so only
 * a frame that address decodes to does (`naturalFor`).
 */
function choose(
  picture: string | undefined,
  match: PageMatch | undefined,
  upscale: boolean,
): Chosen {
  const plain = { picture, key: match?.key, upscale }
  if (picture === undefined || match === undefined) return plain
  const fit = match.fit()
  if (fit === undefined) return plain
  const drawn = frameFor(picture)
  const anchor = upscale
    ? (shapeFor(match.anchor) ??
      (fit.aspectA === undefined ? undefined : { w: fit.aspectA, h: 1 }))
    : naturalFor(match.anchor)
  if (drawn === undefined || anchor === undefined) return plain
  return { ...plain, by: { fit, anchor, drawn } }
}

export interface PageViewProps {
  src: string
  alt: string
  endCell?: boolean
  /**
   * Whether an incoming `src` decodes off-screen and is swapped into view
   * only once ready, or is shown the plain way — set straight onto the one
   * `<img>`, exactly as this component worked before this module existed.
   *
   * `App.tsx` passes `false` in scroll mode. That is not an oversight:
   * scroll mode mounts every group in the edition at once, each `PageView`'s
   * `src` fixed for the component's whole lifetime (it is `loading="lazy"`,
   * below, that bounds *that* burst, not this flag, which only ever matters
   * when a *mounted* component's `src` prop changes under it — single and
   * two-page mode's whole reason for existing, where the same `PageView`
   * instance is reused across a page turn rather than remounted). Decoding
   * every one of scroll mode's images off-screen through the shared
   * `decodeQueue` the moment each mounts would force them all to fetch
   * immediately regardless of `loading="lazy"`'s own effect (see
   * `docs/status.md`) — reintroducing the very burst that attribute exists
   * to bound, just by a different route. See `App.tsx`'s own comment where
   * this is threaded through for the full reasoning.
   */
  buffered: boolean
  /** Caps concurrent decodes across every mounted `PageView` that shares one — `App.tsx` builds a swap queue sized from `prefetchModule`'s `maxConcurrent` and hands it to every instance, so a fast flick's several swap decodes (up to one per mounted `PageView`) draw from one pool rather than each capping itself independently. Deliberately a *different* queue instance from the one `App.tsx`'s prefetch window uses — see its `swapQueue`/`prefetchQueue` doc — so a page turn's own decode can never queue behind prefetch jobs for slots the reader has already moved past. Ignored when `buffered` is false. Defaults to an uncapped queue so this component works standalone. */
  decodeQueue?: DecodeQueue
  /** Builds the off-screen probe image a swap decodes into before presenting — a real, detached `<img>` by default (`newImage`, above); a future test of this component would hand in a fake, the same seam `decode.test.ts` already exercises directly against `presentWhenDecoded`. */
  makeImage?: ImageFactory
  /** Presents this page in the same frame as every other `PageView` whose `src` changed in the same commit — `two` mode's pair, in practice.
   * `App.tsx` builds one instance and hands it to every cell, so the two halves
   * of a spread do not appear one after the other; see `cohort.ts` for why
   * membership is decided by tick rather than by count, and its entry in
   * `docs/superpowers/notes/2026-10-29-code-history-web-src.md` for the
   * measurement. Ignored when `buffered` is false. Defaults to `noCohort`.
   */
  cohort?: Cohort
  /**
   * Draw nothing until the first source has decoded with the rest of its
   * cohort, as every later source waits. Read when this mounts; ignored when
   * `buffered` is false.
   *
   * `GroupView` sets it on the two cells of a pair. A mounted cell otherwise
   * starts on its first source undecoded, so a pair opened cold would show its
   * faster page beside an empty half until the slower one came. Off by default:
   * a page with no partner has nothing to wait for and paints as it arrives.
   */
  holdFirst?: boolean
  /**
   * Called with the source this cell draws, as it draws it, by the `onShown`
   * of the render that asked for it. Called for the first source too, and
   * unbuffered; `undefined` while `holdFirst` keeps the cell empty.
   *
   * Exists so `GroupView.tsx` can lay a two-page group out by what is on screen
   * rather than by where the reader has moved to: state moves per keypress, and
   * a cell's picture waits for its decode.
   */
  onShown?: (src: string | undefined) => void
  /**
   * Page geometry. Defaults to `fitModule.defaults` so this component still
   * works standalone — the same reason `decodeQueue` defaults to an uncapped
   * queue — and so a caller that has not been threaded yet draws what the
   * settings panel says rather than a third behaviour of its own.
   */
  fit?: FitPrefs
  /** The staged opening needs these images even before the reader is visible. */
  eager?: boolean
  /**
   * Width over height, as CSS writes it, of the room held for the page until
   * its image tells its own shape. Set in the strip alone (`stripImages.ts`).
   * A page that fails to load keeps the room, so nothing moves and its place
   * can be scrolled to.
   */
  reserve?: string
  /**
   * Which edge of this box the page's artwork hugs — `pageStyle`'s own
   * parameter, threaded through unchanged. Defaults to `'centre'`, so single
   * mode, scroll mode and any standalone use draw the artwork centred; only the
   * two cells of a real two-page pair ask for anything else, and only `App.tsx`
   * knows which cell it is drawing. See `ArtworkHug` for why the left cell
   * passes `right-edge`.
   */
  hug?: ArtworkHug
  /** The read page this page lines up with; without it the page is drawn as it always was. */
  match?: PageMatch
}

/**
 * One page. `buffered` false shows `src` the plain way. `buffered` true never
 * shows a source until `decode.ts`'s `presentWhenDecoded` says it is ready to
 * paint, so a page turn — this component's `src` prop changing under an
 * instance React keeps mounted across it, rather than a fresh `<img>`
 * remounting — never lands on a blank or half-painted frame.
 *
 * Only one `<img>` is ever in the returned tree at a time; the second "buffer"
 * the mechanism is named for is `makeImage`'s off-screen probe, alive only for
 * the span of one decode and never inserted into the document. A pair of
 * permanently-mounted, role-swapping `<img>` nodes would not do: under a fast
 * flick, a second `src` prop change can arrive before the first swap's decode
 * has settled, and if both targeted the *same* reused buffer node, the second
 * would overwrite the first's `src` mid-decode on a DOM element that might by
 * then already be the visible one — a race that could flash a stale frame onto
 * screen after the reader had already moved past it, which is precisely the bug
 * this component exists to close. A fresh probe per attempt has no such shared
 * mutable node to race over. Which settled decode may then touch the one real
 * `<img>`'s `src` is decided by `ordering.ts`, not by `presentWhenDecoded`'s
 * `stale()` check: that function presents a superseded decode too, so a flick
 * shows pages on the way, and this component hands it `inOrder`, which draws an
 * attempt only if nothing newer has been drawn (O113). `match`: see `Chosen`.
 */
export function PageView({
  src,
  alt,
  endCell,
  buffered,
  decodeQueue,
  makeImage,
  cohort,
  holdFirst,
  onShown,
  fit,
  hug,
  eager,
  reserve,
  match,
}: PageViewProps) {
  // `undefined` is a held first page: nothing drawn yet.
  const [shown, setShown] = useState<string | undefined>(
    holdFirst ? undefined : src,
  )
  const upscale = (fit ?? fitModule.defaults).upscaleToFit
  // The source whose image has come or failed. Another edition's page starts
  // over on the same element, so what counts is this page, not any.
  const [answer, setAnswer] = useState<{ src: string | null; came: boolean }>()
  // What the picture on screen is drawn against; see `Chosen`.
  const [chosen, setChosen] = useState<Chosen>(() =>
    choose(holdFirst ? undefined : src, match, upscale),
  )
  // Whether anything has been drawn, read when the queue reaches a decode.
  const drewRef = useRef(!holdFirst)
  // `onShown` is told in `setShown`'s own batch, so a layout the caller keeps
  // for this picture changes in the commit that draws it; told after the render
  // instead, the picture is on screen in the old layout first. The closure is
  // the one from the render that asked for `next`, which is how the caller
  // knows what it asked for.
  // The correction is chosen in the same batch, with the match that came with
  // `next`; the picture already on screen keeps its own, and the render rule
  // below chooses again for a change of role, in the same render.
  const show = (next: string) => {
    drewRef.current = true
    setShown(next)
    setChosen((kept) =>
      kept.picture === next ? kept : choose(next, match, upscale),
    )
    onShown?.(next)
  }
  // Read inside `presentWhenDecoded`'s `stale` callback at decode-settle
  // time, not at call time — see that function's own doc for why a captured
  // value would be the wrong check.
  const latestRef = useRef(src)
  // Which of this instance's requests may be drawn — `ordering.ts` holds the
  // rule and its tests. One per instance, created once: two cells must not
  // share a counter, or one cell's progress would drop the other's frames.
  const orderRef = useRef<Ordering>(undefined)
  if (orderRef.current === undefined) orderRef.current = createOrdering()
  const order = orderRef.current
  // When `src` last changed: a change that follows another sooner than
  // `RAPID_MS` is a reader pressing on, who would rather see the page than
  // wait for its measurement. Mounting is not a change.
  const changedAtRef = useRef(Number.NEGATIVE_INFINITY)
  const boxRef = useRef<HTMLDivElement>(null)
  const imgRef = useRef<HTMLImageElement>(null)
  // The latest `place` (below), for the `ResizeObserver`, which outlives renders.
  const placeRef = useRef(() => {})

  // A held cell says it draws nothing: the caller's record outlives this
  // component, and would go on naming what was drawn before it mounted.
  // biome-ignore lint/correctness/useExhaustiveDependencies: said once, as this mounts.
  useEffect(() => {
    if (buffered && shown === undefined) onShown?.(undefined)
  }, [])

  // `shown` deliberately does not join this array: it changes as a *result*
  // of this effect (via `setShown` below, once a decode settles), and
  // depending on it would tear the in-flight decode's own effect down and
  // re-run this one the moment that happens — pointless, since by then `src ===
  // shown` and the effect would only record that page as drawn a second time.
  // `src` and `buffered` are the only true inputs to "should a new decode
  // start".
  // biome-ignore lint/correctness/useExhaustiveDependencies: shown changes as a result of this effect; adding it would tear the in-flight decode down and restart it the moment it settles. See above.
  useEffect(() => {
    const now = performance.now()
    const rapid = now - changedAtRef.current < RAPID_MS
    if (latestRef.current !== src) changedAtRef.current = now
    latestRef.current = src
    // The number this `src` occupies among this instance's own `src` changes —
    // the only thing that can order two finished decodes. See `ordering.ts` for
    // why `decode.ts` cannot do it and what goes wrong without it.
    const attempt = order.next()
    const measured = match?.measured
    // **A `src` that starts no decode takes a number too, and is drawn under
    // it.** Two cases start none: a return to the page already drawn, and the
    // unbuffered path. Without a number, `ordering.ts` would have nothing newer
    // to drop a decode still in flight against. A reader who turned and turned
    // back before the page they left had decoded would get that page drawn over
    // the one they came back to, and keep it until `src` next changed; `=` then
    // `0` inside the zoomed decode would leave the zoomed rung drawn at
    // fit-whole, and `-` then `=` would leave the lower rung drawn zoomed.
    // `decode.ts` shows a superseded decode on the promise that it "can never
    // paint over a newer one", and a return is the newest request there is. See
    // O113 in `docs/notes.md`.
    //
    // Unbuffered, this is also what keeps `shown` from going stale —
    // `displayed` below ignores it in this branch (it reads `src` directly),
    // but a caller is free to flip `buffered` back on for an instance React
    // keeps mounted, and that transition must not resume from whatever `shown`
    // last held before it went unbuffered. That includes a buffered decode
    // that settled in the meantime, which the number is what drops.
    if (!buffered || src === shown) {
      order.inOrder(attempt, src, show)
      return
    }
    // Joining the cohort happens here, inside the effect body, which is what
    // puts both cells of a pair in the same one: React flushes a commit's
    // effects in one synchronous pass, so the sibling's `run` call lands before
    // `cohort.ts`'s deferred close can fire. Returning above — on `src ===
    // shown`, or unbuffered — deliberately joins nothing: a cell whose page did
    // not change has nothing to present and must not make the cell beside it
    // wait on a decode that will never start. It does take a number first, and
    // a number orders only what this one cell draws.
    void presentWhenDecoded(
      // Every decode notes the frame it decoded to, so a page is known when it
      // is next an anchor. A page whose match has a measurement to wait on
      // waits for it too, unless the reader is pressing on. `match` is the one
      // that came with `src` and describes it, and is no dependency: a new
      // match for the same page starts no decode, and a change of role is
      // handled below.
      gatedImage(
        makeImage ?? newImage,
        measured !== undefined && !rapid ? measured : undefined,
        WAIT_CAP_MS,
      ),
      decodeQueue ?? unboundedDecodeQueue,
      src,
      // Never superseded while nothing is drawn: the skip is decided for both
      // cells at once, and would drop the one decode of a partner whose page
      // did not change, leaving it empty until the next turn.
      () => drewRef.current && latestRef.current !== src,
      // Monotonic: a decode that finished after a newer one was already drawn
      // is dropped. Everything else is shown, superseded or not, which is what
      // makes a fast flick flip through pages rather than hold one spread and
      // jump.
      (ready) => order.inOrder(attempt, ready, show),
      cohort ?? noCohort,
    )
  }, [src, buffered])

  const displayed = buffered ? shown : src
  // Another role while the picture on screen is the page asked for (the
  // setting turned off, another anchor, Upscale to fit turned) is not a new
  // measurement, so it is chosen again in this render, before anything paints.
  // While another page decodes, the match describes that page, and the picture
  // on screen keeps what it was drawn with.
  if (displayed === src && !sameRole(chosen, displayed, match, upscale))
    setChosen(choose(displayed, match, upscale))
  // Cheap and derived from a prop plus a constant, so computed on every
  // render rather than memoised — the same call `App.tsx` makes for every
  // `sliceFor` read, per that file's own doc on why.
  // `hug` is passed through rather than defaulted here: undefined reaches
  // `pageStyle` as "not given", and its default and the correction's below
  // are `DEFAULT_HUG`, so there is one place the centred case is written down.
  const style = pageStyle(fit ?? fitModule.defaults, hug)
  // A held first page has no `src`, rather than a hidden one, so nothing that
  // reads the `<img>` takes it for a page on screen: the end of the volume, the
  // note overlay, the route waiting on the first `load`. Hidden as well, since
  // the browser draws the alt text of an image with no source.
  const drawn: CSSProperties =
    displayed === undefined ? { ...style, visibility: 'hidden' } : style
  // Another size of the page drawn: its picture stays until that one comes.
  const answered =
    answer?.src != null &&
    displayed !== undefined &&
    samePage(answer.src, displayed)
  const came = answered && answer.came
  // The box around the image holds the room where the image cannot: at its own
  // size until it has come, since a width given to it would enlarge the page,
  // and enlarged once it has failed, since WebKit draws a broken image square
  // whatever ratio it is given.
  const boxHolds =
    reserve !== undefined && (upscale ? answered && !came : !came)
  // At its own size the image changes size as it comes, and the browser lets
  // go of the scroll for a frame in which what it holds on to does that. It
  // holds on to the box instead, which only loses a ratio.
  if (reserve !== undefined && !upscale) drawn.overflowAnchor = 'none'
  if (reserve !== undefined && upscale) {
    // `auto`: the image's own shape as soon as its header has come.
    drawn.aspectRatio = `auto ${reserve}`
  } else if (boxHolds && !answered) {
    // Seen before the box lets go, the art would be centred in the held room
    // and jump to its place after. Not `visibility`, which would take the
    // page away from a screen reader too. As large as the room, or it would
    // be fetched only as the middle of the room comes near.
    drawn.opacity = 0
    drawn.width = '100%'
    drawn.height = '100%'
  }

  // Set on the element rather than through `style`: the transform has to land
  // in the commit that draws the picture, before it paints, and to follow a
  // resize of the box with no render. `pageStyle` sets neither property, so
  // React never writes over them.
  useLayoutEffect(() => {
    const place = () => {
      const img = imgRef.current
      const box = boxRef.current
      if (img === null || box === null) return
      // Kept under the other Upscale to fit while the next page decodes, the
      // anchor's frame may be the wrong kind for how the page is drawn now.
      const by = chosen.upscale === upscale ? chosen.by : undefined
      const at =
        by &&
        correction(by.fit, {
          box: { width: box.clientWidth, height: box.clientHeight },
          anchor: by.anchor,
          drawn: by.drawn,
          upscale,
          hug: hug ?? DEFAULT_HUG,
        })
      if (at) {
        img.style.transform = `translate(${at.x}px, ${at.y}px) scale(${at.k})`
        img.style.transformOrigin = at.origin
        img.setAttribute('data-lined-up', '')
      } else if (img.hasAttribute('data-lined-up')) {
        img.style.removeProperty('transform')
        img.style.removeProperty('transform-origin')
        img.removeAttribute('data-lined-up')
      }
    }
    placeRef.current = place
    place()
  })

  // Only while a measurement is kept: scroll mode mounts every page, and a
  // page with nothing to correct has nothing to redo on a resize.
  const lined = chosen.by !== undefined
  useEffect(() => {
    const box = boxRef.current
    if (!lined || box === null || typeof ResizeObserver === 'undefined') return
    const resized = new ResizeObserver(() => placeRef.current())
    resized.observe(box)
    return () => resized.disconnect()
  }, [lined])

  return (
    <div
      ref={boxRef}
      style={{
        width: '100%',
        height: '100%',
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'center',
        overflow: 'hidden',
        ...(boxHolds && { aspectRatio: reserve }),
      }}
    >
      {/*
        `loading="lazy"` only when unbuffered and outside the staged opening — see
        `PageViewProps.buffered`'s doc for why the two must not both apply to
        one mounted image. In the strip `stripImages.ts` decides. When `buffered` is true, `src` here is `shown`,
        which `presentWhenDecoded` only ever sets to an already-decoded,
        cache-warm value, so there is nothing left for the browser's own
        loading heuristic to defer. `fetchPriority` `high` while buffered,
        the page on screen ahead of the prefetch window's `low`; none in
        scroll mode, where every page is mounted and none is first.
      */}
      <img
        ref={imgRef}
        src={displayed}
        alt={alt}
        data-comic-end-cell={endCell || undefined}
        loading={
          eager
            ? 'eager'
            : buffered
              ? undefined
              : reserve === undefined
                ? 'lazy'
                : stripImageLoading()
        }
        fetchPriority={buffered || eager ? 'high' : undefined}
        style={drawn}
        draggable={false}
        // A page drawn the plain way, with no decode first, is noted here so it
        // is known when it is next an anchor; under the address this component
        // gave, since a real image reads its `src` back resolved.
        onLoad={(event) => {
          const img = event.currentTarget
          const at = img.getAttribute('src')
          if (reserve !== undefined) setAnswer({ src: at, came: true })
          if (at !== null && img.naturalWidth > 0 && img.naturalHeight > 0)
            noteFrame(at, { w: img.naturalWidth, h: img.naturalHeight })
        }}
        onError={(event) => {
          if (reserve === undefined) return
          const src = event.currentTarget.getAttribute('src')
          setAnswer({ src, came: false })
        }}
      />
    </div>
  )
}
