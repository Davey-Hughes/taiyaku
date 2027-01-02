import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { Direction } from '../src/modules/direction'
import type {
  DirectionSnapshot,
  DirectionTarget,
} from '../src/readingDirection'
import { deferred } from './support/async'

interface Contract {
  snapshot: DirectionSnapshot
  writes: Array<Record<string, unknown>>
  headers: Array<{ value: string; direction: Direction; series?: number }>
}

const contract = JSON.parse(
  readFileSync(
    fileURLToPath(
      new URL('../../docs/contracts/reading-direction.json', import.meta.url),
    ),
    'utf8',
  ),
) as Contract

const ADDRESS = '/api/me/reading-direction'

/** What the server takes for a writer: `is_writer_uuid` in its route. */
const WRITER = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i

const SERIES: DirectionTarget = { kind: 'series', id: 42 }
const LIBRARY: DirectionTarget = { kind: 'library', id: 3 }
const WORK: DirectionTarget = { kind: 'work', slug: 'one-shot' }

// The writer and its sequence last as long as the page, so each test loads
// the module as a page does.
let directions: typeof import('../src/readingDirection')
let reads: typeof import('../src/reads')
let pageReads: typeof import('../src/pageReads')

beforeEach(async () => {
  vi.resetModules()
  directions = await import('../src/readingDirection')
  reads = await import('../src/reads')
  pageReads = await import('../src/pageReads')
})

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

/** Every answer given so far, taken in. */
const landed = () =>
  new Promise<void>((resolve) => {
    setTimeout(resolve, 0)
  })

/** A server each of whose PUTs is held until the test answers it. */
function heldServer(snapshot: DirectionSnapshot = contract.snapshot) {
  const puts: Array<{
    init: RequestInit
    body: Record<string, unknown>
    answer: (status: number) => Promise<void>
    lose: () => Promise<void>
  }> = []
  const gets = vi.fn(async () => Response.json(snapshot))
  vi.stubGlobal('fetch', (input: string, init?: RequestInit) => {
    expect(input).toBe(ADDRESS)
    if (init === undefined) return gets()
    expect(init.method).toBe('PUT')
    const held = deferred<Response>()
    init.signal?.addEventListener('abort', () => {
      held.reject(init.signal?.reason)
    })
    puts.push({
      init,
      body: JSON.parse(String(init.body)) as Record<string, unknown>,
      answer: async (status) => {
        held.resolve(
          new Response(status === 204 ? null : 'no series 42', { status }),
        )
        await landed()
      },
      lose: async () => {
        held.reject(new TypeError('Failed to fetch'))
        await landed()
      },
    })
    return held.promise
  })
  return { puts, gets }
}

describe('parseDirection', () => {
  it('reads every header the contract lists', () => {
    expect(contract.headers.length).toBeGreaterThan(0)
    for (const { value, ...fields } of contract.headers)
      expect(directions.parseDirection(value), value).toStrictEqual(fields)
  })

  it.each([null, '', 'up', 'ltr; series=x', 'ltr; series=', 'ltr; series=0'])(
    'gives nothing for %j',
    (header) => {
      expect(directions.parseDirection(header)).toBeUndefined()
    },
  )

  it('passes over a parameter it does not know', () => {
    expect(directions.parseDirection('ltr; later=1')).toStrictEqual({
      direction: 'ltr',
    })
    expect(directions.parseDirection('rtl; later=1; series=42')).toStrictEqual({
      direction: 'rtl',
      series: 42,
    })
  })
})

describe('saveDirection', () => {
  it('sends the five keys of the contract, one writer, and sequences from 1', async () => {
    const { puts } = heldServer()
    const first = directions.saveDirection(SERIES, 'rtl')
    await puts[0].answer(204)
    const second = directions.saveDirection(SERIES, null)
    await puts[1].answer(204)
    expect([await first, await second]).toEqual([true, true])

    const writer = puts[0].body.writer
    expect(writer).toMatch(WRITER)
    expect(puts.map((put) => put.body)).toStrictEqual(
      contract.writes.slice(0, 2).map((write) => ({ ...write, writer })),
    )
    // A tab closed straight after the choice still sends it.
    expect(puts.map((put) => put.init.keepalive)).toEqual([true, true])
    expect(puts[0].init.headers).toEqual({ 'content-type': 'application/json' })
  })

  it('works where crypto.randomUUID is missing, and gives each page load its own writer', async () => {
    const real = globalThis.crypto
    vi.stubGlobal('crypto', {
      getRandomValues: (bytes: Uint8Array<ArrayBuffer>) =>
        real.getRandomValues(bytes),
    })
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'rtl')
    vi.resetModules()
    const nextLoad = await import('../src/readingDirection')
    void nextLoad.saveDirection(SERIES, 'rtl')
    expect(puts.map((put) => put.body.sequence)).toEqual([1, 1])
    for (const put of puts) expect(put.body.writer).toMatch(WRITER)
    expect(puts[1].body.writer).not.toBe(puts[0].body.writer)
  })

  it('sends the last of the choices made for a target while one is out', async () => {
    const { puts } = heldServer()
    const saves = [
      directions.saveDirection(SERIES, 'rtl'),
      directions.saveDirection(SERIES, null),
      directions.saveDirection(SERIES, 'ltr'),
    ]
    expect(puts).toHaveLength(1)
    await puts[0].answer(204)
    expect(puts).toHaveLength(2)
    await puts[1].answer(204)
    expect(await Promise.all(saves)).toEqual([true, true, true])
    expect(puts.map(({ body }) => [body.direction, body.sequence])).toEqual([
      ['rtl', 1],
      ['ltr', 2],
    ])
  })

  it('tells a replaced choice of the failure of the one sent for it', async () => {
    const { puts } = heldServer()
    const saves = [
      directions.saveDirection(SERIES, 'rtl'),
      directions.saveDirection(SERIES, null),
      directions.saveDirection(SERIES, 'ltr'),
    ]
    await puts[0].answer(204)
    await puts[1].answer(500)
    expect(await Promise.all(saves)).toEqual([true, false, false])
  })

  it('has one save out at a time, whatever the targets, and sends them all', async () => {
    const { puts } = heldServer()
    const saves = [SERIES, LIBRARY, WORK].map((target) =>
      directions.saveDirection(target, 'ltr'),
    )
    expect(puts).toHaveLength(1)
    // A refusal lets the next go, as a stored one does.
    await puts[0].answer(404)
    expect(puts).toHaveLength(2)
    await puts[1].answer(204)
    expect(puts).toHaveLength(3)
    await puts[2].answer(204)
    expect(await Promise.all(saves)).toEqual([false, true, true])
    expect(puts.map((put) => put.body.target)).toEqual([SERIES, LIBRARY, WORK])
  })

  it('sends a save the network lost again, unchanged', async () => {
    const { puts } = heldServer()
    const save = directions.saveDirection(SERIES, 'ltr')
    await puts[0].lose()
    expect(puts).toHaveLength(2)
    // The signal is each request's own: it ends the wait for that one.
    const [first, again] = puts.map(({ init }) => ({ ...init, signal: null }))
    expect(again).toStrictEqual(first)
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
    await puts[1].answer(204)
    expect(await save).toBe(true)
    expect(directions.unsavedDirection(SERIES)).toBeUndefined()
  })

  it('gives up a save lost twice, and keeps its choice', async () => {
    const { puts } = heldServer()
    const save = directions.saveDirection(SERIES, 'ltr')
    await puts[0].lose()
    await puts[1].lose()
    expect(await save).toBe(false)
    expect(puts).toHaveLength(2)
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
  })

  it('counts a save unanswered in 15 s as lost, so the next one goes', async () => {
    vi.useFakeTimers()
    const { puts } = heldServer()
    const stuck = directions.saveDirection(SERIES, 'ltr')
    const next = directions.saveDirection(LIBRARY, 'rtl')
    await vi.advanceTimersByTimeAsync(14_999)
    expect(puts).toHaveLength(1)
    await vi.advanceTimersByTimeAsync(1)
    expect(puts).toHaveLength(2)
    expect(puts[1].init.body).toBe(puts[0].init.body)
    await vi.advanceTimersByTimeAsync(14_999)
    expect(puts).toHaveLength(2)
    await vi.advanceTimersByTimeAsync(1)
    expect(await stuck).toBe(false)
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
    expect(puts).toHaveLength(3)
    expect(puts[2].body.target).toEqual(LIBRARY)
    void puts[2].answer(204)
    await vi.advanceTimersByTimeAsync(0)
    expect(await next).toBe(true)
  })

  it.each([204, 500])('keeps no timer once answered %i', async (status) => {
    vi.useFakeTimers()
    const { puts } = heldServer()
    const save = directions.saveDirection(SERIES, 'ltr')
    expect(vi.getTimerCount()).toBe(1)
    void puts[0].answer(status)
    await vi.advanceTimersByTimeAsync(0)
    expect(await save).toBe(status === 204)
    expect(vi.getTimerCount()).toBe(0)
  })

  // A proxy may give up on a server that has stored the choice.
  it.each([502, 503, 504])(
    'counts a save answered %i as lost: sent again, then looked for',
    async (status) => {
      const { puts, gets } = heldServer()
      gets.mockImplementation(async () =>
        Response.json({
          user_id: 7,
          entries: [{ target: SERIES, direction: 'ltr', revision: 2 }],
        }),
      )
      const save = directions.saveDirection(SERIES, 'ltr')
      await puts[0].answer(status)
      expect(puts).toHaveLength(2)
      expect(puts[1].init.body).toBe(puts[0].init.body)
      await puts[1].answer(status)
      expect(gets).toHaveBeenCalledOnce()
      expect(await save).toBe(true)
      expect(directions.unsavedDirection(SERIES)).toBeUndefined()
    },
  )

  it.each([404, 401, 500])('sends a save answered %i once', async (status) => {
    const { puts } = heldServer()
    const save = directions.saveDirection(SERIES, 'ltr')
    await puts[0].answer(status)
    expect(await save).toBe(false)
    expect(puts).toHaveLength(1)
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
  })
})

// Either request may have been stored though neither was answered.
describe('a save lost twice', () => {
  /** What the server holds for the series, as the choices read again. */
  const holding = (direction?: Direction | null) =>
    Response.json({
      user_id: 7,
      entries:
        direction === undefined
          ? []
          : [{ target: SERIES, direction, revision: 2 }],
    })

  const given = () => directions.choiceFor(contract.snapshot, SERIES)

  it.each([
    ['ltr', 'ltr'],
    [null, null],
    [null, undefined],
  ] as const)(
    'is stored, a choice of %j, where the choices read again hold %j',
    async (choice, held) => {
      const { puts, gets } = heldServer()
      gets.mockImplementation(async () => holding(held))
      const save = directions.saveDirection(SERIES, choice)
      const before = directions.directionMark()
      await puts[0].lose()
      expect(gets).not.toHaveBeenCalled()
      await puts[1].lose()
      expect(await save).toBe(true)
      expect(gets).toHaveBeenCalledOnce()
      expect(directions.unsavedSave(SERIES)).toBeUndefined()
      expect(directions.unsavedDirection(SERIES)).toBeUndefined()
      // Landed, as one answered 204 has.
      expect(directions.unsavedDirection(SERIES, before)).toBe(choice)
      expect(
        directions.unsavedDirection(SERIES, directions.directionMark()),
      ).toBeUndefined()
    },
  )

  it.each([
    ['hold another', async () => holding('rtl')],
    ['cannot be read', async () => new Response('no', { status: 500 })],
  ])('has failed once the choices %s, and not before', async (_, answer) => {
    const { puts, gets } = heldServer()
    const read = deferred<void>()
    gets.mockImplementation(async () => {
      await read.promise
      return answer()
    })
    const save = directions.saveDirection(SERIES, 'ltr')
    await puts[0].lose()
    await puts[1].lose()
    expect(given()).toEqual({ direction: 'ltr', notSaved: false })
    read.resolve()
    expect(await save).toBe(false)
    expect(given()).toEqual({ direction: 'rtl', notSaved: true })
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
  })

  it('waits 15 s for the choices, then fails and lets the next one go', async () => {
    vi.useFakeTimers()
    const { puts, gets } = heldServer()
    gets.mockImplementation(() => new Promise(() => {}))
    const save = directions.saveDirection(SERIES, 'ltr')
    void directions.saveDirection(LIBRARY, 'rtl')
    void puts[0].lose()
    await vi.advanceTimersByTimeAsync(0)
    void puts[1].lose()
    await vi.advanceTimersByTimeAsync(14_999)
    expect(gets).toHaveBeenCalledOnce()
    expect(puts).toHaveLength(2)
    await vi.advanceTimersByTimeAsync(1)
    expect(await save).toBe(false)
    expect(puts[2].body.target).toEqual(LIBRARY)
  })

  it('keeps no timer once the choices are read', async () => {
    vi.useFakeTimers()
    const { puts } = heldServer()
    const save = directions.saveDirection(SERIES, 'ltr')
    void puts[0].lose()
    await vi.advanceTimersByTimeAsync(0)
    void puts[1].lose()
    await vi.advanceTimersByTimeAsync(0)
    expect(await save).toBe(false)
    expect(vi.getTimerCount()).toBe(0)
  })

  it.each(['ltr', 'rtl'] as const)(
    'gives way to a newer choice for its target, the choices holding %s',
    async (held) => {
      const { puts, gets } = heldServer()
      gets.mockImplementation(async () => holding(held))
      const older = directions.saveDirection(SERIES, 'ltr')
      const newer = directions.saveDirection(SERIES, 'rtl')
      await puts[0].lose()
      await puts[1].lose()
      expect(await older).toBe(held === 'ltr')
      expect(directions.unsavedDirection(SERIES)).toBe('rtl')
      expect(given()).toEqual({ direction: 'rtl', notSaved: false })
      expect(puts[2].body.direction).toBe('rtl')
      await puts[2].answer(204)
      expect(await newer).toBe(true)
      expect(directions.unsavedDirection(SERIES)).toBeUndefined()
    },
  )

  it.each(['holding it', '401'])(
    'takes nothing from the choices, %s, once its account has signed out',
    async (answered) => {
      const { whenSignedOut } = await import('../src/api')
      const signedOut = vi.fn()
      whenSignedOut(signedOut)
      const { puts, gets } = heldServer()
      const refusal = deferred<Response>()
      // Its body may still be coming though its status came before.
      const held = holding('ltr')
      const body = deferred<unknown>()
      held.json = () => body.promise
      gets.mockImplementation(async () =>
        answered === '401' ? refusal.promise : held,
      )
      const save = directions.saveDirection(SERIES, 'ltr')
      await puts[0].lose()
      await puts[1].lose()
      expect(gets).toHaveBeenCalledOnce()
      reads.emptyReads()
      directions.forgetDirectionSaves()

      const own = directions.directionMark()
      const next = directions.saveDirection(SERIES, null)
      expect(puts).toHaveLength(3)
      refusal.resolve(new Response('', { status: 401 }))
      body.resolve(await holding('ltr').json())
      expect(await save).toBe(false)
      expect(signedOut).not.toHaveBeenCalled()
      expect(directions.unsavedDirection(SERIES, own)).toBeNull()
      expect(reads.entryOf(pageReads.READING_DIRECTIONS)).toBeUndefined()
      await puts[2].answer(204)
      expect(await next).toBe(true)
    },
  )

  it('does not read the choices for one whose account has signed out', async () => {
    const { puts, gets } = heldServer()
    const save = directions.saveDirection(SERIES, 'ltr')
    await puts[0].lose()
    directions.forgetDirectionSaves()
    await puts[1].lose()
    expect(await save).toBe(false)
    expect(gets).not.toHaveBeenCalled()
  })
})

describe('an unsaved choice', () => {
  it('is known in the tick it is made, until it is stored', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'ltr')
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
    expect(directions.unsavedDirection(LIBRARY)).toBeUndefined()
    // One id under two kinds is two targets.
    expect(
      directions.unsavedDirection({ kind: 'library', id: 42 }),
    ).toBeUndefined()
    await puts[0].answer(204)
    expect(directions.unsavedDirection(SERIES)).toBeUndefined()
  })

  it('that clears the target reads as null', () => {
    heldServer()
    void directions.saveDirection(SERIES, null)
    expect(directions.unsavedDirection(SERIES)).toBeNull()
  })

  it('is the newest one, though an older one lands first', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'rtl')
    void directions.saveDirection(SERIES, 'ltr')
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
    await puts[0].answer(204)
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
  })

  it('is held once it has failed until a later one is stored', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'ltr')
    await puts[0].answer(500)
    expect(directions.unsavedDirection(SERIES)).toBe('ltr')
    void directions.saveDirection(SERIES, 'rtl')
    await puts[1].answer(204)
    expect(directions.unsavedDirection(SERIES)).toBeUndefined()
  })
})

// A book's request sent before a save lands may be answered with the
// direction from before it, however late its header is read.
describe('a choice stored since a mark', () => {
  it.each(['ltr', null] as const)('of %j is still given', async (choice) => {
    const { puts } = heldServer()
    const save = directions.saveDirection(SERIES, choice)
    const before = directions.directionMark()
    await puts[0].answer(204)
    expect(await save).toBe(true)
    expect(directions.unsavedDirection(SERIES, before)).toBe(choice)
    expect(directions.unsavedDirection(LIBRARY, before)).toBeUndefined()
    expect(directions.unsavedDirection(SERIES)).toBeUndefined()
  })

  it('is not given to a mark taken after it landed', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'ltr')
    await puts[0].answer(204)
    const after = directions.directionMark()
    expect(directions.unsavedDirection(SERIES, after)).toBeUndefined()
    // Another target's landing does not bring it back.
    void directions.saveDirection(LIBRARY, 'rtl')
    await puts[1].answer(204)
    expect(directions.unsavedDirection(SERIES, after)).toBeUndefined()
    expect(directions.unsavedDirection(LIBRARY, after)).toBe('rtl')
  })

  it('is the second of two, where the mark came between them', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'ltr')
    void directions.saveDirection(SERIES, 'rtl')
    await puts[0].answer(204)
    const between = directions.directionMark()
    await puts[1].answer(204)
    expect(directions.unsavedDirection(SERIES, between)).toBe('rtl')
  })

  it('gives way to a newer choice whose save is out or failed', async () => {
    const { puts } = heldServer()
    const before = directions.directionMark()
    void directions.saveDirection(SERIES, 'ltr')
    await puts[0].answer(204)
    void directions.saveDirection(SERIES, 'rtl')
    expect(directions.unsavedDirection(SERIES, before)).toBe('rtl')
    await puts[1].answer(500)
    expect(directions.unsavedDirection(SERIES, before)).toBe('rtl')
  })

  it('does not outlast a sign-out, nor does the mark', async () => {
    const { puts } = heldServer()
    const mark = directions.directionMark()
    void directions.saveDirection(SERIES, 'ltr')
    await puts[0].answer(204)
    const last = directions.directionMark()
    directions.forgetDirectionSaves()
    expect(directions.unsavedDirection(SERIES, mark)).toBeUndefined()

    // The next account's landings are not the old marks' to match.
    const own = directions.directionMark()
    void directions.saveDirection(SERIES, 'rtl')
    await puts[1].answer(204)
    expect(directions.unsavedDirection(SERIES, mark)).toBeUndefined()
    expect(directions.unsavedDirection(SERIES, last)).toBeUndefined()
    expect(directions.unsavedDirection(SERIES, own)).toBe('rtl')
  })
})

// How a reader opened after the choice hears that its save failed.
describe('the save a book opened by a choice is told of', () => {
  it('is one still out or waiting, for that target alone', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'ltr')
    const waits = directions.saveDirection(LIBRARY, 'ltr')
    const series = directions.unsavedSave(SERIES)
    const library = directions.unsavedSave(LIBRARY)
    expect(library).toBe(waits)
    expect(directions.unsavedSave(WORK)).toBeUndefined()
    await puts[0].answer(500)
    await puts[1].answer(204)
    expect(await Promise.all([series, library])).toEqual([false, true])
  })

  it('is one that failed', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'ltr')
    await puts[0].answer(500)
    expect(await directions.unsavedSave(SERIES)).toBe(false)
  })

  it('is none once stored, nor after a sign-out', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'ltr')
    await puts[0].answer(204)
    expect(directions.unsavedSave(SERIES)).toBeUndefined()
    void directions.saveDirection(SERIES, 'rtl')
    directions.forgetDirectionSaves()
    expect(directions.unsavedSave(SERIES)).toBeUndefined()
  })
})

describe('choiceFor', () => {
  it('gives what is stored, and null where nothing is', () => {
    const { snapshot } = contract
    const given = (direction: Direction | null) => ({
      direction,
      notSaved: false,
    })
    expect(directions.choiceFor(snapshot, SERIES)).toEqual(given('rtl'))
    expect(directions.choiceFor(snapshot, LIBRARY)).toEqual(given(null))
    expect(directions.choiceFor(snapshot, { kind: 'library', id: 42 })).toEqual(
      given(null),
    )
    const reset: DirectionSnapshot = {
      user_id: 7,
      entries: [
        { target: { kind: 'global' }, direction: 'ltr', revision: 1 },
        { target: WORK, direction: null, revision: 2 },
      ],
    }
    expect(directions.choiceFor(reset, WORK)).toEqual(given(null))
  })

  it.each(['ltr', null] as const)(
    'gives a choice of %j whose save is out, and once it failed the stored one, saying so',
    async (choice) => {
      const { puts } = heldServer()
      const given = () => directions.choiceFor(contract.snapshot, SERIES)
      void directions.saveDirection(SERIES, choice)
      expect(given()).toEqual({ direction: choice, notSaved: false })
      await puts[0].answer(500)
      expect(given()).toEqual({ direction: 'rtl', notSaved: true })
      expect(directions.unsavedDirection(SERIES)).toBe(choice)
      // A newer choice of the same is no longer said to have failed.
      void directions.saveDirection(SERIES, choice)
      expect(given()).toEqual({ direction: choice, notSaved: false })
    },
  )

  it('says nothing of a failed choice that is what is stored', async () => {
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'rtl')
    void directions.saveDirection(LIBRARY, null)
    await puts[0].answer(500)
    await puts[1].answer(500)
    for (const target of [SERIES, LIBRARY])
      expect(directions.choiceFor(contract.snapshot, target).notSaved).toBe(
        false,
      )
  })
})

describe('subscribeDirections', () => {
  it('tells of a choice made, replaced, stored, failed and forgotten, with the change in place', async () => {
    const { puts } = heldServer()
    const heard: unknown[] = []
    let last = directions.directionChanges()
    const stop = directions.subscribeDirections(() => {
      expect(directions.directionChanges()).not.toBe(last)
      last = directions.directionChanges()
      heard.push(directions.choiceFor(contract.snapshot, SERIES))
    })
    const told = () => heard.splice(0)
    const given = (direction: Direction | null, notSaved = false) => ({
      direction,
      notSaved,
    })
    void directions.saveDirection(SERIES, 'ltr')
    expect(told()).toEqual([given('ltr')])
    void directions.saveDirection(SERIES, null)
    void directions.saveDirection(SERIES, 'ltr')
    expect(told()).toEqual([given(null), given('ltr')])
    await puts[0].answer(500)
    // The second is the newest, and still out.
    expect(told()).toEqual([given('ltr')])
    await puts[1].answer(500)
    expect(told()).toEqual([given('rtl', true)])
    void directions.saveDirection(SERIES, 'ltr')
    await puts[2].answer(204)
    // `contract.snapshot` is from before it was stored.
    expect(told()).toEqual([given('ltr'), given('rtl')])
    void directions.saveDirection(SERIES, 'ltr')
    directions.forgetDirectionSaves()
    expect(told()).toEqual([given('ltr'), given('rtl')])
    stop()
    void directions.saveDirection(SERIES, 'ltr')
    expect(told()).toEqual([])
  })
})

describe('the read of the choices', () => {
  const drawnChoice = (target: DirectionTarget) => {
    const answer = reads.entryOf(pageReads.READING_DIRECTIONS)?.answer
    return answer && directions.choiceFor(answer, target).direction
  }

  // Its answers were lost, not its requests: either may have been stored.
  it('is read again after a save is lost twice', async () => {
    const { puts, gets } = heldServer()
    const stop = reads.subscribe(ADDRESS, () => {})
    await reads.readSet([pageReads.READING_DIRECTIONS])
    gets.mockImplementation(async () =>
      Response.json({
        user_id: 7,
        entries: [{ target: SERIES, direction: 'ltr', revision: 2 }],
      }),
    )
    void directions.saveDirection(SERIES, 'ltr')
    await puts[0].lose()
    expect(gets).toHaveBeenCalledTimes(1)
    await puts[1].lose()
    expect(gets).toHaveBeenCalledTimes(2)
    expect(drawnChoice(SERIES)).toBe('ltr')
    stop()
  })

  // The refusal is the second request's: the first may have been stored.
  it('is read again after a save is lost and then refused', async () => {
    const { puts, gets } = heldServer()
    const stop = reads.subscribe(ADDRESS, () => {})
    await reads.readSet([pageReads.READING_DIRECTIONS])
    const save = directions.saveDirection(SERIES, 'ltr')
    await puts[0].lose()
    await puts[1].answer(500)
    expect(await save).toBe(false)
    expect(puts).toHaveLength(2)
    expect(gets).toHaveBeenCalledTimes(2)
    stop()
  })

  it('is read again after a save is stored, and not after a refused one', async () => {
    const { puts, gets } = heldServer()
    const stop = reads.subscribe(ADDRESS, () => {})
    await reads.readSet([pageReads.READING_DIRECTIONS])
    expect(drawnChoice(SERIES)).toBe('rtl')
    void directions.saveDirection(SERIES, 'ltr')
    await puts[0].answer(500)
    expect(gets).toHaveBeenCalledTimes(1)
    void directions.saveDirection(SERIES, 'ltr')
    await puts[1].answer(204)
    expect(gets).toHaveBeenCalledTimes(2)
    stop()
  })

  // Between the save's answer and the re-read's, the mark is gone and the
  // answer kept is from before the save.
  it('shows the choice just stored until the re-read lands', async () => {
    const { puts, gets } = heldServer()
    const stop = reads.subscribe(ADDRESS, () => {})
    await reads.readSet([pageReads.READING_DIRECTIONS])
    const again = deferred<Response>()
    gets.mockImplementation(async () => (await again.promise).clone())
    void directions.saveDirection(SERIES, 'ltr')
    void directions.saveDirection(LIBRARY, 'rtl')
    await puts[0].answer(204)
    await puts[1].answer(204)
    expect(directions.unsavedDirection(SERIES)).toBeUndefined()
    expect([drawnChoice(SERIES), drawnChoice(LIBRARY)]).toEqual(['ltr', 'rtl'])
    again.resolve(Response.json({ user_id: 7, entries: [] }))
    await landed()
    expect([drawnChoice(SERIES), drawnChoice(LIBRARY)]).toEqual([null, null])
    stop()
  })
})

describe('forgetDirectionSaves', () => {
  it('sends nothing that waited, and takes nothing from an answer still out', async () => {
    const { puts, gets } = heldServer()
    const stop = reads.subscribe(ADDRESS, () => {})
    const out = directions.saveDirection(SERIES, 'ltr')
    const waited = directions.saveDirection(LIBRARY, 'ltr')
    directions.forgetDirectionSaves()
    expect(await waited).toBe(false)
    expect(directions.unsavedDirection(SERIES)).toBeUndefined()
    expect(directions.unsavedDirection(LIBRARY)).toBeUndefined()

    // The next account's own choice for the same series, sent at once.
    void directions.saveDirection(SERIES, 'rtl')
    expect(puts.map((put) => put.body.direction)).toEqual(['ltr', 'rtl'])
    await puts[0].answer(204)
    expect(await out).toBe(false)
    expect(gets).not.toHaveBeenCalled()
    expect(directions.unsavedDirection(SERIES)).toBe('rtl')
    expect(puts).toHaveLength(2)
    stop()
  })

  it('keeps a late 401 from signing out the next account', async () => {
    const { whenSignedOut } = await import('../src/api')
    const signedOut = vi.fn()
    whenSignedOut(signedOut)
    const { puts } = heldServer()
    void directions.saveDirection(SERIES, 'ltr')
    directions.forgetDirectionSaves()
    await puts[0].answer(401)
    expect(signedOut).not.toHaveBeenCalled()

    // One that is still this account's does sign it out.
    void directions.saveDirection(SERIES, 'ltr')
    await puts[1].answer(401)
    expect(signedOut).toHaveBeenCalledOnce()
    expect(puts).toHaveLength(2)
  })

  it('does not send a lost save again', async () => {
    const { puts } = heldServer()
    const out = directions.saveDirection(SERIES, 'ltr')
    directions.forgetDirectionSaves()
    await puts[0].lose()
    expect(await out).toBe(false)
    expect(puts).toHaveLength(1)
    expect(directions.unsavedDirection(SERIES)).toBeUndefined()
  })
})
