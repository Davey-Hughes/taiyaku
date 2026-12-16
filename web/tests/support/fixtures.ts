import type { At, Chapter, Position, Resolver } from '../../src/resolver'

/**
 * A fake resolver over an explicit slot table.
 *
 * `slots` gives each edition's slot sequence in order; `pairs` maps a
 * `from|to|index` key to the counterpart index, and any key absent from it is
 * a gap. `chapters` maps an `edition|index` key to a `Chapter`, and any key
 * absent from it has none. `credits` maps an edition to its credit pages, and
 * any key absent from it has none — the same non-event `Resolver.credits`
 * gives an unknown edition. Explicit rather than derived, so a test states the
 * alignment it means instead of depending on arithmetic that is already
 * tested in Rust.
 */
export function fakeResolver(
  slots: Record<string, Position[]>,
  pairs: Record<string, number>,
  chapters: Record<string, Chapter> = {},
  credits: Record<string, number[]> = {},
  memberPaths: Record<string, string> = {},
): Resolver & { memberPath: NonNullable<Resolver['memberPath']> } {
  const key = (from: string, to: string, index: number) =>
    `${from}|${to}|${index}`
  const chapterKey = (edition: string, index: number) => `${edition}|${index}`
  return {
    editions: () => Object.keys(slots),
    slotCount: (edition) => slots[edition]?.length,
    slotAt: (edition, index) => slots[edition]?.[index],
    indexOf: (edition, at) => {
      const found = slots[edition]?.findIndex(
        (s) => s.page === at.page && s.half === at.half,
      )
      return found === undefined || found < 0 ? undefined : found
    },
    resolve: (from, to, at) => {
      const index = slots[from]?.findIndex(
        (s) => s.page === at.page && s.half === at.half,
      )
      if (index === undefined || index < 0) return undefined
      if (from === to) return { ...at, via: 'identity' }
      const landedIndex = pairs[key(from, to, index)]
      if (landedIndex === undefined) return undefined
      const landed = slots[to]?.[landedIndex]
      return landed && { ...landed, via: 'direct' }
    },
    chapterAt: (edition, index) => chapters[chapterKey(edition, index)],
    // Derived: the edition's name as the digest, and the slot's own page and
    // half. Two slots never share an anchor, so one taken for the wrong slot
    // is an `at` a test can tell apart.
    memberPage: (edition, index) => {
      const slot = slots[edition]?.[index]
      if (!slot) return undefined
      const at: At = { sha256: edition, nth: 0, page: slot.page }
      if (slot.half) at.half = slot.half === 'L' ? 'left' : 'right'
      return at
    },
    memberPath: (edition, index) =>
      slots[edition]?.[index] ? memberPaths[edition] : undefined,
    credits: (edition) => credits[edition] ?? [],
  }
}

/** Two editions; `b`'s page 2 is a joined spread, so `b` has 9 slots for 8 pages. */
export const whole = (n: number): Position[] =>
  Array.from({ length: n }, (_, page) => ({ page }))

export const bSlots: Position[] = [
  { page: 0 },
  { page: 1 },
  { page: 2, half: 'R' },
  { page: 2, half: 'L' },
  { page: 3 },
  { page: 4 },
  { page: 5 },
  { page: 6 },
  { page: 7 },
]

/** A spread that begins at slot 1, the second half of the first would-be pair. */
export const odd: Position[] = [
  { page: 0 },
  { page: 1, half: 'R' },
  { page: 1, half: 'L' },
  { page: 2 },
]
