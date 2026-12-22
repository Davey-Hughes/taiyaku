// The web's half of docs/contracts/library-arrangement.json: the sidebar's
// model over each arrangement the server answers, the save checks against
// each refusal the server gives, and the client against each answer.
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { Unauthenticated } from '../src/api'
import {
  type ArrangedGroup,
  type Arrangement,
  type ArrangementItem,
  GROUP_LIMIT,
  GROUP_NAME_LIMIT,
  libraryArrangement,
  type SavedItem,
  saveArrangement,
  saveRefusal,
  sidebarRows,
} from '../src/arrangement'
import type { LibraryEntry } from '../src/library'

interface Contract {
  libraries: Array<{ id: number; name: string }>
  arrangements: Array<{
    case: string
    expect: { revision: number; items: ArrangementItem[]; libraries: number[] }
  }>
  saves: {
    stored: Arrangement
    current: Arrangement
    cases: Array<{
      case: string
      code: number
      save: { base: number; items: SavedItem[] }
      answer: Arrangement | string
    }>
    group_count: { limit: number; answer: string }
  }
}

const contract = JSON.parse(
  readFileSync(
    fileURLToPath(
      new URL('../../docs/contracts/library-arrangement.json', import.meta.url),
    ),
    'utf8',
  ),
) as Contract

const names = new Map(contract.libraries.map((one) => [one.id, one.name]))
const entries = (ids: readonly number[]): LibraryEntry[] =>
  ids.map((id) => ({ id, name: names.get(id) ?? '', scanned: true }))

/** The library ids the rows draw, in the order they draw them. */
const drawnLibraries = (rows: ReturnType<typeof sidebarRows>) =>
  rows.flatMap((row) =>
    row.kind === 'group'
      ? row.libraries.map((library) => library.id)
      : [row.library.id],
  )

const groupsOf = (items: readonly ArrangementItem[]) =>
  items.filter((item): item is ArrangedGroup => item.kind === 'group')

describe('the sidebar draws each arrangement the contract answers', () => {
  for (const { case: name, expect: answer } of contract.arrangements) {
    // The status lists its libraries in the arrangement's order; drawn from
    // the reverse as well, the order is seen to come from the arrangement.
    for (const [order, ids] of [
      ['as listed', answer.libraries],
      ['listed in reverse', [...answer.libraries].reverse()],
    ] as const) {
      it(`${name} (${order})`, () => {
        const rows = sidebarRows(entries(ids), answer.items)
        expect(drawnLibraries(rows)).toEqual(answer.libraries)
        const drawnGroups = rows.flatMap((row) =>
          row.kind === 'group' ? [row] : [],
        )
        for (const group of drawnGroups)
          expect(group.libraries.length, `group ${group.id}`).toBeGreaterThan(0)
        expect(drawnGroups.map((group) => group.id)).toEqual(
          groupsOf(answer.items)
            .filter((group) => group.libraries.length > 0)
            .map((group) => group.id),
        )
      })
    }
  }

  it('draws neither group of the empty-group case', () => {
    const empty = contract.arrangements.find((one) =>
      one.case.startsWith('an empty group'),
    )
    expect(empty).toBeDefined()
    if (empty === undefined) return
    const groups = groupsOf(empty.expect.items).map((group) => group.id)
    expect(groups.length).toBe(2)
    const rows = sidebarRows(
      entries(empty.expect.libraries),
      empty.expect.items,
    )
    for (const id of groups)
      expect(
        rows.some((row) => row.kind === 'group' && row.id === id),
        `group ${id}`,
      ).toBe(false)
  })
})

describe('saveRefusal gives the sentence the server answers', () => {
  for (const one of contract.saves.cases) {
    const answer = one.answer
    // A `no group` refusal reads the store, which the client cannot.
    if (
      one.code === 400 &&
      typeof answer === 'string' &&
      answer.startsWith('no group ')
    )
      continue
    it(one.case, () => {
      expect(saveRefusal(one.save.items)).toBe(
        one.code === 400 ? answer : undefined,
      )
    })
  }

  it('refuses a save one group over the limit, and only then', () => {
    const { limit, answer } = contract.saves.group_count
    expect(GROUP_LIMIT).toBe(limit)
    const groups = (count: number): SavedItem[] =>
      Array.from({ length: count }, (_, at) => ({
        kind: 'group',
        name: String(at + 1),
        libraries: [],
      }))
    expect(saveRefusal(groups(limit))).toBeUndefined()
    expect(saveRefusal(groups(limit + 1))).toBe(answer)
  })

  it('counts a name the way the server words its limit', () => {
    const over = contract.saves.cases.find((one) =>
      String(one.answer).startsWith('a group name is at most'),
    )
    expect(String(over?.answer)).toBe(
      `a group name is at most ${GROUP_NAME_LIMIT} characters`,
    )
  })
})

describe('saveArrangement against each answer the contract gives', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  const answering = (status: number, body: unknown) => {
    const fetchMock = vi.fn().mockImplementation(() =>
      Promise.resolve(
        typeof body === 'string'
          ? new Response(body, {
              status,
              headers: { 'content-type': 'text/plain; charset=utf-8' },
            })
          : new Response(JSON.stringify(body), {
              status,
              headers: { 'content-type': 'application/json' },
            }),
      ),
    )
    vi.stubGlobal('fetch', fetchMock)
    return fetchMock
  }

  // `saves.new_ids`: the stored arrangement has given out ids up to its
  // highest group id, and each new group takes the next.
  const firstNewId =
    Math.max(
      ...groupsOf(contract.saves.stored.items).map((group) => group.id),
    ) + 1

  for (const one of contract.saves.cases) {
    it(`${one.case} (${one.code})`, async () => {
      const fetchMock = answering(
        one.code,
        one.code === 409 ? contract.saves.current : one.answer,
      )
      const outcome = await saveArrangement(one.save.base, one.save.items)

      expect(fetchMock).toHaveBeenCalledTimes(1)
      const [path, init] = fetchMock.mock.calls[0] as [string, RequestInit]
      expect(path).toBe('/api/me/library-arrangement')
      expect(init.method).toBe('PUT')
      expect(new Headers(init.headers).get('content-type')).toBe(
        'application/json',
      )
      expect(JSON.parse(String(init.body))).toEqual(one.save)

      if (one.code === 200) {
        expect(outcome).toEqual({ kind: 'saved', arrangement: one.answer })
      } else if (one.code === 409) {
        expect(one.answer).toBe('current')
        expect(outcome).toEqual({
          kind: 'conflict',
          arrangement: contract.saves.current,
        })
      } else {
        expect(outcome).toEqual({ kind: 'refused', message: one.answer })
      }
    })
  }

  it('gives each new group of an accepted save the next id', () => {
    let checked = 0
    for (const one of contract.saves.cases) {
      const answer = one.answer
      if (one.code !== 200 || typeof answer === 'string') continue
      let next = firstNewId
      one.save.items.forEach((item, at) => {
        if (item.kind !== 'group' || item.id !== undefined) return
        expect(answer.items[at], `${one.case}, item ${at}`).toMatchObject({
          kind: 'group',
          id: next,
        })
        next += 1
        checked += 1
      })
    }
    expect(checked).toBeGreaterThan(0)
  })

  it('throws on any other answer', async () => {
    answering(500, 'saving the library arrangement failed')
    await expect(
      saveArrangement(contract.saves.current.revision, []),
    ).rejects.toThrow(/500/)
  })

  it('throws a 401 as every request does', async () => {
    answering(401, 'unauthorized')
    await expect(
      saveArrangement(contract.saves.current.revision, []),
    ).rejects.toBeInstanceOf(Unauthenticated)
  })

  it('reads the arrangement', async () => {
    const fetchMock = answering(200, contract.saves.current)
    expect(await libraryArrangement()).toEqual(contract.saves.current)
    expect(fetchMock.mock.calls[0]?.[0]).toBe('/api/me/library-arrangement')
  })
})
