import { describe, expect, it } from 'vitest'
import { fakeResolver, whole, bSlots } from './support/fixtures'
import {
  display,
  navigate,
  parseReaderTarget,
  restore,
  resumeIndex,
  swap,
  type ReadingState,
} from '../src/reading'

// `a` slots 1,2,3 pair with `b` slots 0,1,2. `a` slot 0 and 4..7 pair with
// nothing, so the gap case is in range.
const r = fakeResolver(
  { a: whole(8), b: bSlots },
  { 'a|b|1': 0, 'a|b|2': 1, 'a|b|3': 2, 'b|a|0': 1, 'b|a|1': 2, 'b|a|2': 3 },
)

const at = (slot: number): ReadingState => ({
  authority: 'a',
  slot,
  viewing: 'a',
})

describe('resumeIndex', () => {
  const positions = [{ edition: 'a' }, { edition: 'b' }]

  it('picks the newest place with no edition asked for', () => {
    expect(resumeIndex(positions, undefined)).toBe(0)
    expect(resumeIndex([], undefined)).toBe(-1)
  })

  it('picks the asked edition’s own place, and none where it has none', () => {
    expect(resumeIndex(positions, 'b')).toBe(1)
    expect(resumeIndex(positions, 'c')).toBe(-1)
  })
})

describe('display', () => {
  it('shows the authority slot itself when viewing the authority', () => {
    expect(display(at(2), r)).toEqual({
      kind: 'at',
      edition: 'a',
      slot: 2,
      via: 'identity',
    })
  })

  it('resolves into the viewed edition when they differ', () => {
    expect(display(swap(at(2), 'b'), r)).toEqual({
      kind: 'at',
      edition: 'b',
      slot: 1,
      via: 'direct',
    })
  })

  it('reports a gap rather than moving to the nearest slot', () => {
    expect(display(swap(at(0), 'b'), r)).toEqual({
      kind: 'gap',
      edition: 'b',
      from: { edition: 'a', slot: 0 },
    })
  })

  it('lands a slot on one half of a joined spread, not on the whole page', () => {
    expect(display(swap(at(3), 'b'), r)).toEqual({
      kind: 'at',
      edition: 'b',
      slot: 2,
      via: 'direct',
    })
  })
})

describe('swap', () => {
  it('never moves authority, so a swap cannot drift', () => {
    const start = at(2)
    const there = swap(start, 'b')
    expect(there.authority).toBe('a')
    expect(there.slot).toBe(2)
    expect(there.viewing).toBe('b')
  })

  it('returns exactly where it started, over every paired slot', () => {
    for (const slot of [1, 2, 3]) {
      expect(swap(swap(at(slot), 'b'), 'a')).toEqual(at(slot))
    }
  })

  it('returns exactly where it started even from a gap', () => {
    expect(swap(swap(at(0), 'b'), 'a')).toEqual(at(0))
  })
})

describe('navigate', () => {
  it('moves authority to the edition being viewed', () => {
    const there = navigate(swap(at(2), 'b'), 1)
    expect(there).toEqual({ authority: 'b', slot: 1, viewing: 'b' })
  })
})

describe('restore', () => {
  it('starts at slot 0 of the hub when nothing is stored', () => {
    expect(restore(undefined, 'a', r)).toEqual({
      authority: 'a',
      slot: 0,
      viewing: 'a',
    })
  })

  it('starts at the stored position, viewing the edition it was stored against', () => {
    expect(restore({ edition: 'b', slot: 5 }, 'a', r)).toEqual({
      authority: 'b',
      slot: 5,
      viewing: 'b',
    })
  })

  it('trusts a stored slot on the hub itself rather than resetting to 0', () => {
    // The hub is only a fallback for "nothing recorded yet" — a stored
    // position, even on the hub, must not be forced back to slot 0.
    expect(restore({ edition: 'a', slot: 7 }, 'a', r)).toEqual({
      authority: 'a',
      slot: 7,
      viewing: 'a',
    })
  })

  it('falls back to the start of the edition when the stored slot is past its end', () => {
    // `a` has 8 slots (indices 0..7, per `whole(8)` above) — a sidecar
    // re-solved after this was written could easily have shrunk it. Landing
    // at slot 0 is the honest move: it stays on the edition the reader was
    // actually reading, rather than guessing a slot near wherever the new
    // boundary happens to fall — guessing "last slot" would just be a
    // different silent wrong page.
    expect(restore({ edition: 'a', slot: 8 }, 'a', r)).toEqual({
      authority: 'a',
      slot: 0,
      viewing: 'a',
    })
  })

  it('falls back to the hub when the stored edition no longer exists', () => {
    // Distinct from an out-of-range slot: there is no slot space at all to
    // place the reader in an edition the sidecar no longer defines (renamed
    // or dropped), so this is exactly the "nothing recorded" case.
    expect(restore({ edition: 'gone', slot: 3 }, 'a', r)).toEqual({
      authority: 'a',
      slot: 0,
      viewing: 'a',
    })
  })
})

describe('restore on a volume handoff', () => {
  const resolver = fakeResolver({ en: whole(20), jp: whole(16) }, {})
  const carriedEdition = 'jp'

  it.each([
    [undefined, { authority: 'jp', slot: 0, viewing: 'jp' }],
    [
      { edition: 'jp', slot: 12 },
      { authority: 'jp', slot: 12, viewing: 'jp' },
    ],
    [
      { edition: 'en', slot: 12 },
      { authority: 'en', slot: 12, viewing: 'jp' },
    ],
    [
      { edition: 'en', slot: 20 },
      { authority: 'jp', slot: 0, viewing: 'jp' },
    ],
    [
      { edition: 'en', slot: -1 },
      { authority: 'jp', slot: 0, viewing: 'jp' },
    ],
    [
      { edition: 'missing', slot: 12 },
      { authority: 'jp', slot: 0, viewing: 'jp' },
    ],
  ])('carries jp when the stored position is %j', (progress, expected) => {
    expect(restore(progress, 'en', resolver, { carriedEdition })).toEqual(
      expected,
    )
  })

  it('restores normally when the carried edition is missing', () => {
    expect(
      restore({ edition: 'en', slot: 12 }, 'jp', resolver, {
        carriedEdition: 'missing',
      }),
    ).toEqual({ authority: 'en', slot: 12, viewing: 'en' })
  })

  it('lands at the end of the carried edition over saved progress', () => {
    expect(
      restore({ edition: 'en', slot: 12 }, 'en', resolver, {
        carriedEdition,
        landAtEnd: true,
      }),
    ).toEqual({ authority: 'jp', slot: 15, viewing: 'jp' })
  })

  it('lands at the end of the saved edition even when its saved slot is stale', () => {
    expect(
      restore({ edition: 'jp', slot: 20 }, 'en', resolver, { landAtEnd: true }),
    ).toEqual({ authority: 'jp', slot: 15, viewing: 'jp' })
  })

  it('lands at the end of the hub when neither edition exists', () => {
    expect(
      restore({ edition: 'gone', slot: 12 }, 'en', resolver, {
        carriedEdition: 'missing',
        landAtEnd: true,
      }),
    ).toEqual({ authority: 'en', slot: 19, viewing: 'en' })
  })
})

describe('restore on a comic handoff into a mixed-format volume', () => {
  const resolver = fakeResolver(
    { novel: whole(20), empty: whole(0), raw: whole(8), translated: whole(10) },
    {},
  )
  const comicEditionKeys = ['removed', 'empty', 'raw', 'translated']

  it('starts at the first comic with pages when the hub is an EPUB', () => {
    expect(restore(undefined, 'novel', resolver, { comicEditionKeys })).toEqual(
      { authority: 'raw', slot: 0, viewing: 'raw' },
    )
  })

  it('keeps the comic hub over another eligible default and rejects an EPUB carry', () => {
    expect(
      restore(undefined, 'translated', resolver, {
        carriedEdition: 'novel',
        comicEditionKeys,
      }),
    ).toEqual({ authority: 'translated', slot: 0, viewing: 'translated' })
  })

  it('starts the carried comic without interpreting an EPUB bookmark as comic progress', () => {
    expect(
      restore({ edition: 'novel', slot: 5 }, 'novel', resolver, {
        carriedEdition: 'translated',
        comicEditionKeys,
      }),
    ).toEqual({ authority: 'translated', slot: 0, viewing: 'translated' })
  })

  it('keeps the saved comic bookmark as authority while showing the carried comic', () => {
    expect(
      restore({ edition: 'raw', slot: 5 }, 'novel', resolver, {
        carriedEdition: 'translated',
        comicEditionKeys,
      }),
    ).toEqual({ authority: 'raw', slot: 5, viewing: 'translated' })
  })

  it('lands backward at the default comic ending when the saved edition is an EPUB', () => {
    expect(
      restore({ edition: 'novel', slot: 5 }, 'novel', resolver, {
        comicEditionKeys,
        landAtEnd: true,
      }),
    ).toEqual({ authority: 'raw', slot: 7, viewing: 'raw' })
  })

  it('throws when no eligible comic edition has any slots', () => {
    expect(() =>
      restore(undefined, 'novel', resolver, {
        comicEditionKeys: ['removed', 'empty'],
      }),
    ).toThrow('No comic edition for this volume')
  })
})

describe('parseReaderTarget and explicit edition/page handoff', () => {
  it('parses valid ?edition= and 0-based ?page= query params and ignores invalid ones', () => {
    expect(parseReaderTarget('')).toBeUndefined()
    expect(parseReaderTarget('?foo=bar')).toBeUndefined()
    expect(parseReaderTarget('?edition=')).toBeUndefined()
    expect(parseReaderTarget('?edition=raw')).toEqual({ startEdition: 'raw' })
    expect(parseReaderTarget('?edition=raw&page=0')).toEqual({
      startEdition: 'raw',
      startPage: 0,
    })
    expect(parseReaderTarget('?edition=en%20alt&page=27')).toEqual({
      startEdition: 'en alt',
      startPage: 27,
    })
    expect(parseReaderTarget('?edition=raw&page=-1')).toEqual({
      startEdition: 'raw',
    })
    expect(parseReaderTarget('?edition=raw&page=03')).toEqual({
      startEdition: 'raw',
    })
    expect(parseReaderTarget('?edition=raw&page=abc')).toEqual({
      startEdition: 'raw',
    })
    expect(parseReaderTarget('?page=5')).toEqual({ startPage: 5 })
  })

  it('opens directly at explicit (startEdition, startPage), including joined spreads', () => {
    // Page 2 in `bSlots` is a joined spread (slots 2 and 3, halves L and R);
    // slotForPage must pick the first half in reading order (slot 2).
    expect(
      restore({ edition: 'a', slot: 5 }, 'a', r, {
        startEdition: 'b',
        startPage: 2,
      }),
    ).toEqual({ authority: 'b', slot: 2, viewing: 'b' })

    // Left-only or right-only spread halves resolve via their present half.
    const halfResolver = fakeResolver(
      { halfL: [{ page: 0, half: 'L' }], halfR: [{ page: 0, half: 'R' }] },
      {},
    )
    expect(
      restore(undefined, 'halfL', halfResolver, {
        startEdition: 'halfL',
        startPage: 0,
      }),
    ).toEqual({ authority: 'halfL', slot: 0, viewing: 'halfL' })
    expect(
      restore(undefined, 'halfR', halfResolver, {
        startEdition: 'halfR',
        startPage: 0,
      }),
    ).toEqual({ authority: 'halfR', slot: 0, viewing: 'halfR' })

    // Explicit page out of range falls back to slot 0 of startEdition.
    expect(
      restore({ edition: 'a', slot: 5 }, 'a', r, {
        startEdition: 'b',
        startPage: 99,
      }),
    ).toEqual({ authority: 'b', slot: 0, viewing: 'b' })

    // Explicit startPage without startEdition jumps within saved or fallback edition.
    expect(
      restore({ edition: 'b', slot: 1 }, 'a', r, { startPage: 2 }),
    ).toEqual({ authority: 'b', slot: 2, viewing: 'b' })
    expect(restore(undefined, 'a', r, { startPage: 4 })).toEqual({
      authority: 'a',
      slot: 4,
      viewing: 'a',
    })
    expect(
      restore({ edition: 'b', slot: 1 }, 'a', r, { startPage: 99 }),
    ).toEqual({ authority: 'b', slot: 1, viewing: 'b' })

    // Edition without page resumes the place handed over only if it is in that
    // edition. `openWork` chooses which place that is.
    expect(
      restore({ edition: 'b', slot: 1 }, 'a', r, { startEdition: 'b' }),
    ).toEqual({ authority: 'b', slot: 1, viewing: 'b' })
    expect(
      restore({ edition: 'a', slot: 5 }, 'a', r, { startEdition: 'b' }),
    ).toEqual({ authority: 'b', slot: 0, viewing: 'b' })

    // Unknown startEdition falls back to normal restore.
    expect(
      restore({ edition: 'a', slot: 5 }, 'a', r, {
        startEdition: 'gone',
        startPage: 2,
      }),
    ).toEqual({ authority: 'a', slot: 5, viewing: 'a' })
  })
})

// Nearly free and nearly tautological as written: `swap` only sets `viewing`,
// so this cannot fail while `swap` stays one line. It earns its place anyway,
// as the regression guard for the day someone "optimises" `swap` to resolve
// eagerly and write position — exactly the drift the project notes' swap gotcha
// warns about.
describe('the round-trip seam', () => {
  it('A to B to A returns to the starting slot, for every slot of every ordered pair', () => {
    for (const from of r.editions()) {
      for (const to of r.editions()) {
        const count = r.slotCount(from)!
        for (let slot = 0; slot < count; slot++) {
          const start: ReadingState = { authority: from, slot, viewing: from }
          const back = swap(swap(start, to), from)
          expect(back, `${from} slot ${slot} via ${to}`).toEqual(start)
        }
      }
    }
  })
})
