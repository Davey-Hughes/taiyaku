import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'
import type { Arrangement, SavedItem } from '../src/arrangement'
import {
  adoptIds,
  describePlace,
  type EditItem,
  editItems,
  moveTo,
  placeOf,
  placesFor,
  type RowRef,
  renamed,
  standIn,
  step,
  toSave,
  withNewGroup,
  withoutGroup,
} from '../src/arrangementEdit'

interface Contract {
  saves: {
    stored: Arrangement
    cases: Array<{
      code: number
      save: { base: number; items: SavedItem[] }
      answer: Arrangement | string
    }>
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

/** Frozen all the way down, so a move that edits its input throws. */
const frozen = <T>(value: T): T => {
  if (typeof value === 'object' && value !== null) {
    for (const inner of Object.values(value)) frozen(inner)
    Object.freeze(value)
  }
  return value
}

// [G7 Manga [11, 12], L15, G8 Ebooks []]
const items = frozen(
  editItems({
    revision: 3,
    items: [
      { kind: 'group', id: 7, name: 'Manga', libraries: [11, 12] },
      { kind: 'library', id: 15 },
      { kind: 'group', id: 8, name: 'Ebooks', libraries: [] },
    ],
  }),
)

const names: ReadonlyMap<number, string> = new Map([
  [11, 'Volumes'],
  [12, 'Raw'],
  [15, 'comics'],
])

const library = (id: number): RowRef => ({ kind: 'library', id })
const group = (key: string): RowRef => ({ kind: 'group', key })

/** Each item as a short string: `g7[11,12]` for a group, `15` for a library. */
const shape = (list: readonly EditItem[] | undefined) =>
  list?.map((item) =>
    item.kind === 'group'
      ? `${item.key}[${item.libraries.join(',')}]`
      : String(item.id),
  )

describe('editItems', () => {
  it("keys a stored group by its id and copies the arrangement's order", () => {
    expect(items).toStrictEqual([
      { kind: 'group', key: 'g7', id: 7, name: 'Manga', libraries: [11, 12] },
      { kind: 'library', id: 15 },
      { kind: 'group', key: 'g8', id: 8, name: 'Ebooks', libraries: [] },
    ])
  })

  it("saves the contract's stored arrangement back as it was read", () => {
    expect(toSave(editItems(contract.saves.stored))).toStrictEqual(
      contract.saves.stored.items,
    )
  })
})

describe('placesFor', () => {
  it("offers a library every top-level slot and every group's every slot, in reading order", () => {
    expect(placesFor(items, library(15))).toStrictEqual([
      { index: 0 },
      { group: 'g7', index: 0 },
      { group: 'g7', index: 1 },
      { group: 'g7', index: 2 },
      { index: 1 },
      { group: 'g8', index: 0 },
      { index: 2 },
    ])
  })

  it('takes a grouped library out of its group before listing the slots', () => {
    expect(placesFor(items, library(12))).toStrictEqual([
      { index: 0 },
      { group: 'g7', index: 0 },
      { group: 'g7', index: 1 },
      { index: 1 },
      { index: 2 },
      { group: 'g8', index: 0 },
      { index: 3 },
    ])
  })

  it('offers a group the top-level slots alone', () => {
    const topLevel = [{ index: 0 }, { index: 1 }, { index: 2 }]
    expect(placesFor(items, group('g7'))).toStrictEqual(topLevel)
    expect(placesFor(items, group('g8'))).toStrictEqual(topLevel)
  })

  it("offers Ebooks' only slot to a library and never to a group", () => {
    const ebooks = { group: 'g8', index: 0 }
    expect(placesFor(items, library(11))).toContainEqual(ebooks)
    expect(placesFor(items, library(15))).toContainEqual(ebooks)
    for (const key of ['g7', 'g8'])
      expect(
        placesFor(items, group(key)).filter(
          (place) => place.group !== undefined,
        ),
      ).toStrictEqual([])
  })
})

describe('placeOf', () => {
  it("gives the row's own slot among the places it is offered", () => {
    expect(placeOf(items, library(11))).toStrictEqual({ group: 'g7', index: 0 })
    expect(placeOf(items, library(12))).toStrictEqual({ group: 'g7', index: 1 })
    expect(placeOf(items, library(15))).toStrictEqual({ index: 1 })
    expect(placeOf(items, group('g7'))).toStrictEqual({ index: 0 })
    expect(placeOf(items, group('g8'))).toStrictEqual({ index: 2 })
  })
})

describe('step', () => {
  it('steps a library down from the top level into Ebooks, at index 0', () => {
    expect(shape(step(items, library(15), 1))).toStrictEqual([
      'g7[11,12]',
      'g8[15]',
    ])
  })

  it('steps a library up from the top level into Manga, at its foot', () => {
    expect(shape(step(items, library(15), -1))).toStrictEqual([
      'g7[11,12,15]',
      'g8[]',
    ])
  })

  it("steps Manga's last library down out of it, below it", () => {
    expect(shape(step(items, library(12), 1))).toStrictEqual([
      'g7[11]',
      '12',
      '15',
      'g8[]',
    ])
  })

  it("steps Manga's first library up out of it, above it", () => {
    expect(shape(step(items, library(11), -1))).toStrictEqual([
      '11',
      'g7[12]',
      '15',
      'g8[]',
    ])
  })

  it('steps a group past a whole group, never into it', () => {
    expect(shape(step(items, group('g7'), 1))).toStrictEqual([
      '15',
      'g7[11,12]',
      'g8[]',
    ])
    expect(shape(step(items, group('g8'), -1))).toStrictEqual([
      'g7[11,12]',
      'g8[]',
      '15',
    ])
  })

  it('gives undefined past either end', () => {
    expect(step(items, group('g7'), -1)).toBeUndefined()
    expect(step(items, group('g8'), 1)).toBeUndefined()
    const first = moveTo(items, library(11), { index: 0 })
    expect(step(first, library(11), -1)).toBeUndefined()
    const last = moveTo(items, library(15), { index: 2 })
    expect(step(last, library(15), 1)).toBeUndefined()
  })
})

describe('describePlace', () => {
  it('names the group and the place inside it, counting the row', () => {
    expect(describePlace(items, library(12), names)).toBe('in Manga, 2 of 2')
    expect(describePlace(items, library(11), names)).toBe('in Manga, 1 of 2')
    const inEbooks = moveTo(items, library(15), { group: 'g8', index: 0 })
    expect(describePlace(inEbooks, library(15), names)).toBe(
      'in Ebooks, 1 of 1',
    )
  })

  it('names the top-level item before the row, a group or a library', () => {
    expect(describePlace(items, library(15), names)).toBe(
      'top level, after Manga',
    )
    expect(describePlace(items, group('g8'), names)).toBe(
      'top level, after comics',
    )
  })

  it('names a library the names do not hold by its id', () => {
    expect(describePlace(items, group('g8'), new Map())).toBe(
      'top level, after 15',
    )
  })

  it('says first at the top of the top level', () => {
    expect(describePlace(items, group('g7'), names)).toBe('top level, first')
    const first = moveTo(items, library(12), { index: 0 })
    expect(describePlace(first, library(12), names)).toBe('top level, first')
  })
})

describe('moveTo', () => {
  it('puts a library into a group at the index given', () => {
    expect(
      shape(moveTo(items, library(11), { group: 'g8', index: 0 })),
    ).toStrictEqual(['g7[12]', '15', 'g8[11]'])
    expect(
      shape(moveTo(items, library(15), { group: 'g7', index: 1 })),
    ).toStrictEqual(['g7[11,15,12]', 'g8[]'])
  })

  it('refuses a group inside a group, and a row the items do not hold', () => {
    expect(() => moveTo(items, group('g8'), { group: 'g7', index: 0 })).toThrow(
      /cannot go in g7/,
    )
    expect(() => moveTo(items, library(11), { group: 'g9', index: 0 })).toThrow(
      /cannot go in g9/,
    )
    expect(() => placeOf(items, library(14))).toThrow(/does not hold/)
    expect(() => placeOf(items, group('g9'))).toThrow(/does not hold/)
  })

  it('puts a group between top-level items', () => {
    expect(shape(moveTo(items, group('g8'), { index: 0 }))).toStrictEqual([
      'g8[]',
      'g7[11,12]',
      '15',
    ])
  })
})

describe('withoutGroup', () => {
  it('puts its libraries at the top level where it was, in order', () => {
    expect(shape(withoutGroup(items, 'g7'))).toStrictEqual([
      '11',
      '12',
      '15',
      'g8[]',
    ])
    expect(shape(withoutGroup(items, 'g8'))).toStrictEqual(['g7[11,12]', '15'])
  })
})

describe('standIn', () => {
  const without = (...ids: number[]) =>
    frozen(
      items.flatMap((item): EditItem[] =>
        item.kind === 'group'
          ? [
              {
                ...item,
                libraries: item.libraries.filter((id) => !ids.includes(id)),
              },
            ]
          : ids.includes(item.id)
            ? []
            : [item],
      ),
    )

  it('gives what now stands where a library was in its group', () => {
    expect(standIn(items, library(11), without(11))).toEqual(library(12))
  })

  it('gives the library above where the group’s last one went', () => {
    expect(standIn(items, library(12), without(12))).toEqual(library(11))
  })

  it('gives the group itself where no library is left in it', () => {
    expect(standIn(items, library(12), without(11, 12))).toEqual(group('g7'))
  })

  it('gives what now stands where a top-level row was', () => {
    expect(standIn(items, library(15), without(15))).toEqual(group('g8'))
    expect(standIn(items, group('g7'), withoutGroup(items, 'g7'))).toEqual(
      library(11),
    )
  })

  it('gives the last row where the top level ends above', () => {
    expect(standIn(items, group('g8'), withoutGroup(items, 'g8'))).toEqual(
      library(15),
    )
  })

  it('gives what stands where the group was, a library gone with it', () => {
    expect(standIn(items, library(12), frozen([items[1], items[2]]))).toEqual(
      library(15),
    )
  })

  it('gives nothing where nothing is left', () => {
    expect(standIn(items, library(15), [])).toBeUndefined()
  })
})

describe('withNewGroup', () => {
  it("adds an empty group without an id at the top level's end", () => {
    const added = withNewGroup(items, 'Later', 'new1')
    expect(shape(added)).toStrictEqual(['g7[11,12]', '15', 'g8[]', 'new1[]'])
    expect(added.at(-1)).toStrictEqual({
      kind: 'group',
      key: 'new1',
      name: 'Later',
      libraries: [],
    })
  })
})

describe('renamed', () => {
  it('renames the one group', () => {
    expect(
      renamed(items, 'g8', 'Books').map((item) =>
        item.kind === 'group' ? item.name : item.id,
      ),
    ).toStrictEqual(['Manga', 15, 'Books'])
  })
})

describe('toSave', () => {
  it('sends a group without its key, and a new one without an id', () => {
    expect(toSave(withNewGroup(items, 'Later', 'new1'))).toStrictEqual([
      { kind: 'group', id: 7, name: 'Manga', libraries: [11, 12] },
      { kind: 'library', id: 15 },
      { kind: 'group', id: 8, name: 'Ebooks', libraries: [] },
      { kind: 'group', name: 'Later', libraries: [] },
    ])
  })
})

describe('adoptIds', () => {
  /** A save's items as the editor would hold them, a new group keyed `new<n>`. */
  const asSent = (saved: readonly SavedItem[]): EditItem[] =>
    saved.map((item, n) =>
      item.kind === 'library'
        ? item
        : { ...item, key: item.id === undefined ? `new${n}` : `g${item.id}` },
    )

  /** `saves.new_ids`: one above the highest group id the stored arrangement holds. */
  const highestStored = Math.max(
    ...contract.saves.stored.items.flatMap((item) =>
      item.kind === 'group' ? [item.id] : [],
    ),
  )

  it("gives the first 200 case's new group the id its answer gives", () => {
    const [first] = contract.saves.cases
    expect(first.code).toBe(200)
    const sent = asSent(first.save.items)
    expect(toSave(sent)).toStrictEqual(first.save.items)
    const newKeys = sent.flatMap((item) =>
      item.kind === 'group' && item.id === undefined ? [item.key] : [],
    )
    expect(newKeys).toHaveLength(1)
    expect(adoptIds(sent, first.answer as Arrangement)).toStrictEqual(
      new Map([[newKeys[0], highestStored + 1]]),
    )
  })

  it("gives every 200 case's new groups their ids, in the order sent", () => {
    for (const saved of contract.saves.cases.filter(
      (one) => one.code === 200,
    )) {
      const sent = asSent(saved.save.items)
      const newKeys = sent.flatMap((item) =>
        item.kind === 'group' && item.id === undefined ? [item.key] : [],
      )
      expect(adoptIds(sent, saved.answer as Arrangement)).toStrictEqual(
        new Map(newKeys.map((key, n) => [key, highestStored + 1 + n])),
      )
    }
  })
})
