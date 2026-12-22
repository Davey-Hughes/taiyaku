import type { ImageFactory } from '../decode'
import type { ArtworkHug } from '../modules/fit'
import type { Frame } from '../viewport'
import type { DrawFit } from './cache'
import { LANDSCAPE_ASPECT } from './matcher'

/**
 * How long a page waits for its measurement before it is drawn without it:
 * with the typical correction of its pair of files, or none.
 */
export const WAIT_CAP_MS = 500
/** A page whose previous change came sooner than this does not wait. */
export const RAPID_MS = 350

const REGISTRY_SIZE = 64
const frames = new Map<string, Frame>()

/** The address without its `w`, so one page at any rendition shares a shape. */
function shapeKey(src: string): string {
  const at = src.indexOf('?')
  if (at < 0) return src
  const path = src.slice(0, at)
  const query = src.slice(at + 1)
  const rest = query.split('&').filter((p) => p !== '' && !/^w=/.test(p))
  return rest.length ? `${path}?${rest.join('&')}` : path
}

/** Records the size a page decoded to; the oldest address goes once there are too many. */
export function noteFrame(src: string, frame: Frame): void {
  frames.delete(src)
  frames.set(src, frame)
  while (frames.size > REGISTRY_SIZE) {
    const oldest = frames.keys().next()
    if (oldest.done) break
    frames.delete(oldest.value)
  }
}

/** The frame decoded at this address exactly. */
export function frameFor(src: string): Frame | undefined {
  return frames.get(src)
}

/** A frame decoded for this page at any size: the address without its `w`. */
export function shapeFor(src: string): Frame | undefined {
  const exact = frames.get(src)
  if (exact) return exact
  const key = shapeKey(src)
  let found: Frame | undefined
  for (const [address, frame] of frames)
    if (shapeKey(address) === key) found = frame
  return found
}

/** The long edge an address asks for; one with no `w` asks for the page's own size. */
function longEdgeAsked(src: string): number {
  const at = src.indexOf('?')
  const asked =
    at < 0
      ? undefined
      : src
          .slice(at + 1)
          .split('&')
          .find((p) => /^w=/.test(p))
  return asked === undefined ? Number.POSITIVE_INFINITY : Number(asked.slice(2))
}

/**
 * The frame this address decodes to, known without decoding it: the one noted
 * at it, or one noted for the same page where that address asked for more
 * than the page has and this one asks for no less. The server sends a page
 * that fits inside its `w` as it is (`within_long_edge` in
 * `crates/taiyaku-serve/src/cover.rs`), so both decode to that page; a
 * resized page's long edge is the `w` it was asked at.
 */
export function naturalFor(src: string): Frame | undefined {
  const exact = frames.get(src)
  if (exact) return exact
  const key = shapeKey(src)
  const wanted = longEdgeAsked(src)
  let found: Frame | undefined
  for (const [address, frame] of frames) {
    const edge = Math.max(frame.w, frame.h)
    if (
      shapeKey(address) === key &&
      edge < longEdgeAsked(address) &&
      edge <= wanted
    )
      found = frame
  }
  return found
}

/** The height the art takes in its box: what `pageStyle`'s `contain` sizing draws. */
export function artHeight(
  box: { width: number; height: number },
  frame: Frame,
  upscale: boolean,
): number {
  const h = Math.min(box.height, box.width / (frame.w / frame.h))
  return upscale ? h : Math.min(h, frame.h)
}

export interface Correction {
  k: number
  x: number
  y: number
  origin: string
}

/**
 * The scale and translate that put the drawn page's art on the anchor's.
 *
 * A landscape page on either side has no single page of art to line up, so
 * it gets none. The origin is the art's centre, or its seam edge where
 * `pageStyle`'s `objectPosition` puts the art against a seam; there the
 * sideways shift is left out, since the pages are meant to meet.
 */
export function correction(
  fit: DrawFit,
  at: {
    box: { width: number; height: number }
    anchor: Frame
    drawn: Frame
    upscale: boolean
    hug: ArtworkHug
  },
): Correction | undefined {
  const { box, anchor, drawn, upscale, hug } = at
  if (box.width <= 0 || box.height <= 0) return undefined
  if (anchor.w <= 0 || anchor.h <= 0 || drawn.w <= 0 || drawn.h <= 0)
    return undefined
  if (
    anchor.w / anchor.h >= LANDSCAPE_ASPECT ||
    drawn.w / drawn.h >= LANDSCAPE_ASPECT
  )
    return undefined
  const hA = artHeight(box, anchor, upscale)
  const hB = artHeight(box, drawn, upscale)
  return {
    k: (fit.s * hA) / hB,
    x: hug === 'centre' ? -fit.dx * hA : 0,
    y: -fit.dy * hA,
    origin:
      hug === 'left-edge'
        ? '0% 50%'
        : hug === 'right-edge'
          ? '100% 50%'
          : '50% 50%',
  }
}

/**
 * Wraps an image factory so each decode notes the size the page decoded to
 * and then waits for `wait`, up to `capMs`. A failed decode is passed on at
 * once: the page is presented as it is, as `decodeTo` does.
 */
export function gatedImage(
  make: ImageFactory,
  wait?: () => Promise<unknown>,
  capMs: number = WAIT_CAP_MS,
): ImageFactory {
  return () => {
    const inner = make()
    // A real image answers `src` with the resolved URL, while the reader asks by the address it gave.
    let assigned = ''
    return {
      get src() {
        return inner.src
      },
      set src(value: string) {
        assigned = value
        inner.src = value
      },
      async decode() {
        await inner.decode()
        const size = inner as unknown as {
          naturalWidth?: number
          naturalHeight?: number
        }
        if (size.naturalWidth && size.naturalHeight)
          noteFrame(assigned, { w: size.naturalWidth, h: size.naturalHeight })
        if (!wait) return
        let timer: ReturnType<typeof setTimeout> | undefined
        const cap = new Promise<void>((resolve) => {
          timer = setTimeout(resolve, capMs)
        })
        const settled = Promise.resolve()
          .then(wait)
          .then(
            () => undefined,
            () => undefined,
          )
        try {
          await Promise.race([settled, cap])
        } finally {
          clearTimeout(timer)
        }
      },
    }
  }
}

/** What `PageView` needs to draw a page lined up with the read page. */
export interface PageMatch {
  /** Names the pair and the anchor: a new key with the same picture on screen is a change of role. */
  key: string
  /** The read page's address as the reader draws it. */
  anchor: string
  /** Read when a picture is presented, and kept while it shows. */
  fit(): DrawFit | undefined
  /**
   * Settles once the pair is measured, or failed; waited on up to the cap.
   * Absent where the page is presented together with its anchor, as Compare
   * editions presents its two cells: a wait would hold the read page too.
   */
  measured?: () => Promise<void>
}
