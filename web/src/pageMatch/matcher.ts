/**
 * The page matcher: the uniform scale and shift that lay page B over page A,
 * found by normalised cross-correlation, coarse to fine. Pure and DOM-free so
 * the worker can run it and the node tests and the shared contract
 * (`docs/contracts/page-match.json`) can hold it. The values are the design's
 * table: `docs/superpowers/specs/2026-12-21-page-matching-design.md`,
 * "The measurement".
 */

/** A greyscale page, row by row: 0 is black, 255 white. */
export interface Gray {
  width: number
  height: number
  data: Float32Array
}

/**
 * Where B lies over A: the correlation, the scale B needs (drawn at A's
 * height) to match A, and B's offset in A's page heights.
 */
export interface Placement {
  /** -1 when no position could be scored. */
  score: number
  s: number
  dx: number
  dy: number
}

export type Measurement =
  | {
      kind: 'matched'
      score: number
      s: number
      dx: number
      dy: number
      aspectA: number
      aspectB: number
    }
  | { kind: 'weak'; score: number; aspectA: number; aspectB: number }
  | { kind: 'blank'; aspectA: number; aspectB: number }
  | { kind: 'landscape'; aspectA: number; aspectB: number }

/** At least this is a match: `docs/notes.md`, "Page matching across editions", has the scores it sits between. */
export const MATCH_SCORE = 0.45
/** A page whose grey deviates less than this is nearly blank and has nothing to lock on to. */
export const BLANK_DEVIATION = 20
/** A page at least this wide for its height is a joined spread or a wide page: no counterpart lines up with it. */
export const LANDSCAPE_ASPECT = 1
/** Both pages are compared this many pixels high. */
export const GRAY_HEIGHT = 480
/** Stored with every cached measurement: bump it when a change here changes what is measured, and every pair is measured again. */
export const MATCHER_VERSION = 1
/** A window of B flatter than this per pixel is not scored: its correlation would be noise over a spread near zero. */
const FLAT_VARIANCE = 25

/** Luma of an RGBA buffer, by the weights of the contract's grey. */
export function toGray(
  rgba: ArrayLike<number>,
  width: number,
  height: number,
): Gray {
  const data = new Float32Array(width * height)
  for (let i = 0; i < data.length; i++)
    data[i] =
      0.299 * rgba[i * 4] + 0.587 * rgba[i * 4 + 1] + 0.114 * rgba[i * 4 + 2]
  return { width, height, data }
}

interface Taps {
  first: number
  weights: Float32Array
}

/**
 * Triangle-filter taps taking `from` samples to `to`. Shrinking widens the
 * triangle to the ratio, so every source sample counts and a downscale does
 * not alias; each output's taps sum to one.
 */
function taps(from: number, to: number): Taps[] {
  const ratio = from / to
  const reach = Math.max(1, ratio)
  const all: Taps[] = []
  for (let out = 0; out < to; out++) {
    const centre = (out + 0.5) * ratio
    const first = Math.max(0, Math.trunc(centre - reach + 0.5))
    const end = Math.min(from, Math.trunc(centre + reach + 0.5))
    const weights = new Float32Array(end - first)
    let total = 0
    for (let i = first; i < end; i++) {
      const weight = Math.max(0, 1 - Math.abs((i - centre + 0.5) / reach))
      weights[i - first] = weight
      total += weight
    }
    for (let i = 0; i < weights.length; i++) weights[i] /= total
    all.push({ first, weights })
  }
  return all
}

/** `page` resampled to `width` by `height`, across then down; the page itself when the size is unchanged. */
export function resize(page: Gray, width: number, height: number): Gray {
  if (page.width === width && page.height === height) return page
  const across = taps(page.width, width)
  const down = taps(page.height, height)
  const rows = new Float32Array(width * page.height)
  for (let x = 0; x < width; x++) {
    const { first, weights } = across[x]
    for (let y = 0; y < page.height; y++) {
      const start = y * page.width + first
      let sum = 0
      for (let i = 0; i < weights.length; i++)
        sum += page.data[start + i] * weights[i]
      rows[y * width + x] = sum
    }
  }
  const data = new Float32Array(width * height)
  for (let y = 0; y < height; y++) {
    const { first, weights } = down[y]
    for (let i = 0; i < weights.length; i++) {
      const weight = weights[i]
      const start = (first + i) * width
      for (let x = 0; x < width; x++)
        data[y * width + x] += weight * rows[start + x]
    }
  }
  return { width, height, data }
}

const atHeight = (page: Gray, height: number): Gray =>
  resize(page, Math.round((page.width * height) / page.height), height)

/** `centre` ± `half` in `step`s; the epsilon keeps the last step, which float addition can land a hair past. */
function steps(centre: number, half: number, step: number): number[] {
  const all: number[] = []
  for (let s = centre - half; s <= centre + half + 1e-9; s += step) all.push(s)
  return all
}

/**
 * One level of the search. A's middle, 20% to 80% across and down, is the
 * template, so margins that differ between scans do not count; it is matched
 * against B scaled by each of `scales` at `height`, at every whole-pixel
 * position within `reach` of `from`'s shift.
 */
function searchLevel(
  a: Gray,
  b: Gray,
  height: number,
  scales: number[],
  from: { dx: number; dy: number },
  reach: number,
): Placement {
  const top = Math.round(0.2 * height)
  const left = Math.round(0.2 * a.width)
  const rows = Math.round(0.8 * height) - top
  const cols = Math.round(0.8 * a.width) - left
  const n = rows * cols
  const template = new Float32Array(n)
  let mean = 0
  for (let y = 0; y < rows; y++)
    for (let x = 0; x < cols; x++)
      mean += template[y * cols + x] = a.data[(y + top) * a.width + x + left]
  mean /= n
  let energy = 0
  for (let i = 0; i < n; i++) {
    template[i] -= mean
    energy += template[i] * template[i]
  }
  const norm = Math.sqrt(energy)
  let best: Placement = { score: -1, s: 1, dx: 0, dy: 0 }
  // A flat middle correlates with nothing, so nothing is scored.
  if (norm < 1) return best
  const bWidth = (b.width * height) / b.height
  for (const s of scales) {
    const w = Math.round(bWidth * s)
    const h = Math.round(height * s)
    const scaled = resize(b, w, h).data
    const cx = Math.round(from.dx * height + left - a.width / 2 + w / 2)
    const cy = Math.round(from.dy * height + top - height / 2 + h / 2)
    for (let y0 = cy - reach; y0 <= cy + reach; y0++) {
      if (y0 < 0 || y0 + rows > h) continue
      for (let x0 = cx - reach; x0 <= cx + reach; x0++) {
        if (x0 < 0 || x0 + cols > w) continue
        let cross = 0
        let sum = 0
        let squares = 0
        for (let y = 0; y < rows; y++) {
          const start = (y0 + y) * w + x0
          const t = y * cols
          for (let x = 0; x < cols; x++) {
            const v = scaled[start + x]
            cross += v * template[t + x]
            sum += v
            squares += v * v
          }
        }
        const spread = squares - (sum * sum) / n
        if (spread < FLAT_VARIANCE * n) continue
        const score = cross / (Math.sqrt(spread) * norm)
        if (score > best.score)
          best = {
            score,
            s,
            dx: (x0 - w / 2 - (left - a.width / 2)) / height,
            dy: (y0 - h / 2 - (top - height / 2)) / height,
          }
      }
    }
  }
  return best
}

/** The scale and shift that lay `b` over `a`, coarse to fine; a level that scores nothing ends the search. */
export function matchPages(a: Gray, b: Gray): Placement {
  // Levels 1 and 2 shrink B from one 240 px copy, level 3 from 480 px.
  const b240 = atHeight(b, 240)
  const one = searchLevel(
    atHeight(a, 120),
    b240,
    120,
    steps(1.02, 0.22, 0.02),
    { dx: 0, dy: 0 },
    7,
  )
  if (one.score < 0) return one
  const two = searchLevel(
    atHeight(a, 240),
    b240,
    240,
    steps(one.s, 0.02, 0.005),
    one,
    2,
  )
  if (two.score < 0) return two
  return searchLevel(
    atHeight(a, 480),
    atHeight(b, 480),
    480,
    steps(two.s, 0.005, 0.0025),
    two,
    2,
  )
}

/** The population standard deviation of a page's grey. */
function deviation(page: Gray): number {
  const n = page.data.length
  let sum = 0
  for (let i = 0; i < n; i++) sum += page.data[i]
  const mean = sum / n
  let squares = 0
  for (let i = 0; i < n; i++) squares += (page.data[i] - mean) ** 2
  return Math.sqrt(squares / n)
}

/** Width over height, or 0 for a page with no pixels, which has no shape. */
function aspectOf(page: Gray): number {
  return page.width > 0 && page.height > 0 ? page.width / page.height : 0
}

/** What lays `b` over `a`, or why nothing does; landscape is judged first, then blank. */
export function measurePair(a: Gray, b: Gray): Measurement {
  const aspectA = aspectOf(a)
  const aspectB = aspectOf(b)
  if (aspectA >= LANDSCAPE_ASPECT || aspectB >= LANDSCAPE_ASPECT)
    return { kind: 'landscape', aspectA, aspectB }
  // A page with no pixels has nothing to lock on to, nor a deviation to read.
  if (
    aspectA === 0 ||
    aspectB === 0 ||
    deviation(a) < BLANK_DEVIATION ||
    deviation(b) < BLANK_DEVIATION
  )
    return { kind: 'blank', aspectA, aspectB }
  const { score, s, dx, dy } = matchPages(a, b)
  if (score >= MATCH_SCORE)
    return { kind: 'matched', score, s, dx, dy, aspectA, aspectB }
  return { kind: 'weak', score, aspectA, aspectB }
}

/** The same measurement seen from the other page: `b` as the read page. */
export function invert(m: Measurement): Measurement {
  const swapped = { aspectA: m.aspectB, aspectB: m.aspectA }
  if (m.kind === 'matched')
    return {
      ...m,
      ...swapped,
      s: 1 / m.s,
      dx: -m.dx / m.s,
      dy: -m.dy / m.s,
    }
  return { ...m, ...swapped }
}
