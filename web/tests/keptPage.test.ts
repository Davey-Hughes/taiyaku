/**
 * Which page stays mounted under a reader: `arrive` over each location the
 * router delivers, from the page slot's state at the one before. Each test is
 * named for its row in Task 4's table in
 * the plan `2026-11-28-page-under-reader.md`.
 */
import { NavigationType } from 'react-router'
import { describe, expect, it } from 'vitest'
import { BENEATH, BENEATH_ADDRESS } from '../src/back'
import {
  type Arrival,
  arrive,
  buildPage,
  firstPages,
  type LocationValue,
  type Pages,
  readerAt,
  readerDrew,
} from '../src/keptPage'

const { Pop, Push, Replace } = NavigationType

/** What the router hands a render at `path` (query included), reached by `type`. */
function loc(
  path: string,
  key: string,
  type: NavigationType,
  state: unknown = null,
): LocationValue {
  const [pathname, query] = path.split('?')
  const search = query === undefined ? '' : `?${query}`
  return {
    location: { pathname, search, hash: '', state, key },
    navigationType: type,
  }
}

/** A reader's O431 mark naming `address` as the entry under it. */
function mark(address: string) {
  return { [BENEATH]: address.split('?')[0], [BENEATH_ADDRESS]: address }
}

/** Series 7 with an edition chosen, the entry a reader is opened from. */
const SERIES: Arrival = { at: loc('/series/7?edition=en', 's7', Push), idx: 1 }
/** The series page shown. */
const ON_SERIES: Pages = {
  page: { id: 0, hidden: false },
  drawn: false,
  reveals: 0,
  nextId: 1,
  last: SERIES,
}
/** Volume 1's reader, pushed over the series page. */
const READER: Arrival = { at: loc('/read/v1', 'r1', Push), idx: 2 }
/** The reader having drawn, the series page hidden under it. */
const READING: Pages = {
  page: { id: 0, hidden: true, at: SERIES.at },
  drawn: true,
  reveals: 0,
  nextId: 1,
  last: READER,
}
/** The reader having drawn, waiting to build the page its mark names. */
const PENDING: Pages = {
  pending: '/series/7?edition=en',
  drawn: true,
  reveals: 0,
  nextId: 1,
  last: READER,
}
/** The reader having drawn, with nothing under it. */
const NOTHING: Pages = { drawn: true, reveals: 0, nextId: 1, last: READER }
const BUILT_AT = '/series/7?edition=en&library=2'
/** The reader having drawn, a page built from its mark hidden under it. */
const BUILT: Pages = {
  page: {
    id: 4,
    hidden: true,
    address: BUILT_AT,
    at: loc(BUILT_AT, 'kept', Pop),
  },
  drawn: true,
  reveals: 2,
  nextId: 5,
  last: READER,
}

describe('readerAt', () => {
  it.each([
    ['/read/v1', true],
    ['/book/b1', true],
    ['/series/7', false],
    ['/', false],
    ['/read', false],
    ['/read/v1/more', false],
  ])('%s is a reader: %s', (path, reader) => {
    expect(readerAt(path)).toBe(reader)
  })
})

describe('arrive', () => {
  it.each([
    ['/series/7?edition=en', true],
    ['/series/7?edition=en', false],
    ['/works/v1', true],
    ['/works/v1', false],
    ['/', false],
    ['/?q=kaguya', false],
  ])(
    'A1: hides the page a reader is pushed over: %s, putsUnder %s',
    (path, putsUnder) => {
      const from: Arrival = { at: loc(path, 'p', Push), idx: 1 }
      const pages = arrive({ ...ON_SERIES, last: from }, READER, putsUnder)
      expect(pages).toEqual({
        page: { id: 0, hidden: true, at: from.at },
        drawn: false,
        reveals: 0,
        nextId: 1,
        last: READER,
      })
      expect(pages.page?.at).toBe(from.at)
    },
  )

  it.each([
    ['/', true],
    ['/?q=kaguya', true],
    ['/proposals', false],
    ['/proposals', true],
    ['/config', false],
  ])(
    'A2: keeps nothing under a reader pushed over %s, putsUnder %s',
    (path, putsUnder) => {
      const from: Arrival = { at: loc(path, 'p', Push), idx: 1 }
      expect(arrive({ ...ON_SERIES, last: from }, READER, putsUnder)).toEqual({
        drawn: false,
        reveals: 0,
        nextId: 1,
        last: READER,
      })
    },
  )

  it('A3: hides the series page under a reader entered by Forward', () => {
    const forward: Arrival = { at: loc('/read/v1', 'r1', Pop), idx: 2 }
    const pages = arrive(ON_SERIES, forward, true)
    expect(pages).toEqual({
      page: { id: 0, hidden: true, at: SERIES.at },
      drawn: false,
      reveals: 0,
      nextId: 1,
      last: forward,
    })
    expect(pages.page?.at).toBe(SERIES.at)
  })

  it.each([
    ['a Back into a reader', '/series/7', 1, 0],
    ['a jump two entries on', '/series/7', 1, 3],
    ['no idx on the reader', '/series/7', 1, undefined],
    ['no idx on the page', '/series/7', undefined, 2],
    ['a Forward from a page not kept', '/proposals', 1, 2],
  ])(
    'A4: keeps nothing under a reader entered by any other POP: %s',
    (_, path, fromIdx, toIdx) => {
      const from: Arrival = { at: loc(path, 'p', Push), idx: fromIdx }
      const to: Arrival = { at: loc('/read/v1', 'r1', Pop), idx: toIdx }
      expect(arrive({ ...ON_SERIES, last: from }, to, true)).toEqual({
        drawn: false,
        reveals: 0,
        nextId: 1,
        last: to,
      })
    },
  )

  it('A5: keeps nothing under a reader that replaced the page', () => {
    const to: Arrival = { at: loc('/read/v1', 'r1', Replace), idx: 1 }
    expect(arrive(ON_SERIES, to, true)).toEqual({
      drawn: false,
      reveals: 0,
      nextId: 1,
      last: to,
    })
  })

  it.each([
    ['the page kept', 'a replace', Replace, READING],
    ['the page kept', 'a push', Push, READING],
    ['the address pending', 'a replace', Replace, PENDING],
    ['the address pending', 'a push', Push, PENDING],
  ])(
    'B1: keeps %s under a reader at its own address after %s',
    (_under, _how, type, start) => {
      const to: Arrival = { at: loc('/read/v1', 'r2', type), idx: 2 }
      expect(arrive(start, to, true)).toEqual({ ...start, last: to })
    },
  )

  it.each([
    ['/read/v2', 'the page kept', READING],
    ['/book/b1', 'the page kept', READING],
    ['/read/v2', 'the address pending', PENDING],
  ])(
    'B2: drops what is under a reader for another reader at %s: %s',
    (path, _, start) => {
      const to: Arrival = { at: loc(path, 'r2', Push), idx: 3 }
      expect(arrive(start, to, true)).toEqual({
        drawn: false,
        reveals: 0,
        nextId: 1,
        last: to,
      })
    },
  )

  it.each([
    ['/read/vol-2', '/series/7?edition=jp', true],
    ['/read/other-edition', '/series/7?edition=en', false],
    ['/read/other-series', '/series/8?edition=jp', false],
  ])(
    'on replace to %s with beneath %s, keeps the hidden page: %s',
    (path, beneath, keepsPage) => {
      const address = '/series/7?edition=jp'
      const series: Arrival = { at: loc(address, 's7', Push), idx: 1 }
      const first: Arrival = {
        at: loc('/read/vol-1', 'r1', Push, mark(address)),
        idx: 2,
      }
      const reading = readerDrew(arrive(firstPages(series), first, true))
      const replacement: Arrival = {
        at: loc(path, 'r2', Replace, mark(beneath)),
        idx: 2,
      }

      const pages = arrive(reading, replacement, true)

      expect(pages.page?.id).toBe(keepsPage ? 0 : undefined)
      expect(pages.pending).toBe(keepsPage ? undefined : beneath)
    },
  )

  it('keeps the page under a reader whose address is replaced by the other reader’s, for the same work', () => {
    const work: Arrival = { at: loc('/works/vol-1', 'w1', Push), idx: 1 }
    const read: Arrival = {
      at: loc('/read/vol-1?edition=novel', 'r1', Push),
      idx: 2,
    }
    const reading = readerDrew(arrive(firstPages(work), read, true))
    const replacedBy = (path: string) =>
      arrive(reading, { at: loc(path, 'b1', Replace), idx: 2 }, true)
    const pushed: Arrival = { at: loc('/book/vol-1', 'b1', Push), idx: 3 }

    const book = replacedBy('/book/vol-1?edition=novel')
    expect(book.page).toEqual({ id: 0, hidden: true, at: work.at })
    expect(book.drawn).toBe(false)
    const back: Arrival = { at: loc('/works/vol-1', 'w1', Pop), idx: 1 }
    expect(arrive(book, back, true).page).toEqual({ id: 0, hidden: false })

    expect(replacedBy('/book/vol-2').page).toBeUndefined()
    expect(arrive(reading, pushed, true).page).toBeUndefined()
  })

  it.each([
    ['the page kept', READING, '/series/7?edition=en'],
    ['the page built', BUILT, BUILT_AT],
    ['the address pending', PENDING, '/series/7?edition=en'],
  ])(
    'C1: keeps what is under a reader whose mark names %s',
    (_, start, address) => {
      const to: Arrival = {
        at: loc('/read/v1', 'r2', Replace, mark(address)),
        idx: 2,
      }
      expect(arrive(start, to, true)).toEqual({ ...start, last: to })
    },
  )

  it.each([
    ['another series than the page kept', READING, '/series/8'],
    ['another edition than the page kept', READING, '/series/7?edition=jp'],
    ['another address than the one pending', PENDING, '/series/8'],
  ])(
    'C2: drops what is under a reader whose mark names %s, and waits to build that',
    (_, start, address) => {
      const to: Arrival = {
        at: loc('/read/v1', 'r2', Push, mark(address)),
        idx: 3,
      }
      expect(arrive(start, to, true)).toEqual({
        pending: address,
        drawn: true,
        reveals: 0,
        nextId: 1,
        last: to,
      })
    },
  )

  it('C2: drops the page a reader was pushed over where its mark names another', () => {
    const to: Arrival = {
      at: loc('/read/v1', 'r1', Push, mark('/series/8')),
      idx: 2,
    }
    expect(arrive(ON_SERIES, to, true)).toEqual({
      pending: '/series/8',
      drawn: false,
      reveals: 0,
      nextId: 1,
      last: to,
    })
  })

  it.each([
    [
      'kept, by its entry’s key',
      READING,
      loc('/series/7?edition=en', 's7', Pop),
    ],
    ['built, by its whole address', BUILT, loc(BUILT_AT, 'b9', Pop)],
  ])(
    'D1: shows the page under a reader again on a POP to its entry: %s',
    (_, start, at) => {
      const to: Arrival = { at, idx: 1 }
      expect(arrive(start, to, true)).toEqual({
        page: { id: start.page?.id, hidden: false },
        drawn: false,
        reveals: start.reveals + 1,
        nextId: start.nextId,
        last: to,
      })
    },
  )

  it.each([
    [
      'a POP to another entry at its address',
      READING,
      loc('/series/7?edition=en', 'o1', Pop),
    ],
    ['a push to its address', READING, loc('/series/7?edition=en', 's7', Push)],
    [
      'a replace with its address',
      READING,
      loc('/series/7?edition=en', 's7', Replace),
    ],
    [
      'a POP to the built page’s path with another query',
      BUILT,
      loc('/series/7?edition=en', 'b9', Pop),
    ],
    [
      'a POP before the page is built',
      PENDING,
      loc('/series/7?edition=en', 's7', Pop),
    ],
    ['a POP with nothing kept', NOTHING, loc('/', 'h1', Pop)],
  ])(
    'D2: shows a new page on any other way out of a reader: %s',
    (_, start, at) => {
      const to: Arrival = { at, idx: 1 }
      expect(arrive(start, to, true)).toEqual({
        page: { id: start.nextId, hidden: false },
        drawn: false,
        reveals: start.reveals,
        nextId: start.nextId + 1,
        last: to,
      })
    },
  )

  it.each([Push, Pop, Replace])(
    'E1: keeps the page shown from one library page to another by %s',
    (type) => {
      const to: Arrival = { at: loc('/series/8', 's8', type), idx: 2 }
      const pages = arrive(ON_SERIES, to, true)
      expect(pages).toEqual({ ...ON_SERIES, last: to })
      expect(pages.page).toBe(ON_SERIES.page)
    },
  )
})

describe('firstPages', () => {
  it.each(['/read/v1', '/book/b1'])(
    'F1: waits to build the page the mark of a reader opened first at %s names',
    (path) => {
      const at: Arrival = {
        at: loc(path, 'default', Pop, mark('/series/7?edition=en')),
        idx: 2,
      }
      expect(firstPages(at)).toEqual({
        pending: '/series/7?edition=en',
        drawn: false,
        reveals: 0,
        nextId: 0,
        last: at,
      })
    },
  )

  it.each([
    ['its path alone', { [BENEATH]: '/series/7' }],
    ['no mark', null],
  ])('F2: keeps nothing under a reader opened first with %s', (_, state) => {
    const at: Arrival = { at: loc('/read/v1', 'default', Pop, state), idx: 2 }
    expect(firstPages(at)).toEqual({
      drawn: false,
      reveals: 0,
      nextId: 0,
      last: at,
    })
  })

  it.each(['/series/7', '/', '/proposals'])(
    'F3: shows the library page a tab opens at: %s',
    (path) => {
      const at: Arrival = { at: loc(path, 'default', Pop), idx: 0 }
      expect(firstPages(at)).toEqual({
        page: { id: 0, hidden: false },
        drawn: false,
        reveals: 0,
        nextId: 1,
        last: at,
      })
    },
  )
})

describe('readerDrew', () => {
  it('G1: marks the reader drawn', () => {
    const start: Pages = { ...PENDING, drawn: false }
    expect(readerDrew(start)).toEqual({ ...start, drawn: true })
  })
})

describe('buildPage', () => {
  it.each([
    [BUILT_AT, '/series/7', '?edition=en&library=2'],
    ['/series/7', '/series/7', ''],
    ['/works/bisque%20%E2%99%A1', '/works/bisque%20%E2%99%A1', ''],
  ])(
    'G2: builds the page pending hidden, at its whole address %s',
    (address, pathname, search) => {
      const start: Pages = {
        pending: address,
        drawn: true,
        reveals: 1,
        nextId: 3,
        last: READER,
      }
      expect(buildPage(start, address)).toEqual({
        page: {
          id: 3,
          hidden: true,
          address,
          at: {
            location: { pathname, search, hash: '', state: null, key: 'kept' },
            navigationType: Pop,
          },
        },
        drawn: true,
        reveals: 1,
        nextId: 4,
        last: READER,
      })
    },
  )

  it.each([
    ['another address is pending', { ...PENDING, pending: '/series/8' }],
    ['nothing is pending', NOTHING],
    ['the reader has gone', { ...PENDING, last: SERIES }],
  ])('G3: builds nothing when %s', (_, start) => {
    expect(buildPage(start, '/series/7?edition=en')).toBe(start)
  })
})
