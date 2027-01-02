import type { ReaderModule } from '../module'

export type Direction = 'rtl' | 'ltr'

/** How the account reads a book, and the series a choice made in it is kept for. */
export interface SentDirection {
  direction: Direction
  /** Absent for a book in no series. */
  series?: number
}

/**
 * What a `taiyaku-reading-direction` header says; `undefined` for none, or
 * one this build can't read. A parameter it does not know is passed over, so
 * a server can add one. `readingDirection.ts` hands this on; it is here so
 * that `api.ts` can call it and still import none of its own callers.
 */
export function parseDirection(
  header: string | null,
): SentDirection | undefined {
  const [direction, ...parameters] = (header ?? '')
    .split(';')
    .map((part) => part.trim())
  if (direction !== 'rtl' && direction !== 'ltr') return undefined
  const named = parameters.find((parameter) => /^series(=|$)/.test(parameter))
  if (named === undefined) return { direction }
  const series = Number(/^series=([1-9]\d*)$/.exec(named)?.[1])
  return Number.isSafeInteger(series) ? { direction, series } : undefined
}

/** The other direction. */
export const turned = (direction: Direction): Direction =>
  direction === 'rtl' ? 'ltr' : 'rtl'

/** `directionModule`'s own declared intent string — read here by `App.tsx` rather than duplicated as a literal. */
export const TOGGLE_INTENT = 'direction:toggle'

/**
 * `d`, a key and nothing kept in the browser: the account keeps the direction
 * (`readingDirection.ts`).
 */
export const directionModule: ReaderModule<Record<string, never>> = {
  id: 'direction',
  label: 'Reading direction',
  defaults: {},
  keys: [
    {
      key: 'd',
      intent: TOGGLE_INTENT,
      label: 'flip this series between right-to-left and left-to-right',
    },
  ],
}

/**
 * Which way a physical arrow key turns the page.
 *
 * The arrows are *physical* — `ArrowRight` is the key on the right of the
 * keyboard, and `keys.ts` is right to report it as `by: 1` without knowing
 * anything about the work. What that means for the reader is not physical: in
 * a right-to-left work the next page is drawn to the **left**, so pressing
 * `→` to advance would move the reader away from the page they are about to
 * read.
 *
 * This is the one place that mapping lives. `App.tsx` puts a `step` intent
 * through it before applying it, `Filmstrip` lays its rail out the same way,
 * and `modules/help.ts` asks it which arrow advances so the help cannot say
 * `→ next page` to a reader for whom it is false. Three consumers, one rule —
 * the alternative is each deciding for itself, which lets the filmstrip run
 * left-to-right under a right-to-left work.
 *
 * `ltr` is the identity.
 */
export function stepFor(by: 1 | -1, reading: Direction): 1 | -1 {
  if (reading !== 'rtl') return by
  return by === 1 ? -1 : 1
}
