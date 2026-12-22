/**
 * The Account page's Libraries editor, as data: the arrangement the editor
 * holds, the places a row may land, and each move, step and edit it makes,
 * apart from the component so each is checked without drawing it
 * (`docs/superpowers/specs/2026-12-18-library-groups-design.md`, "Editor").
 * Every function returns new items and leaves the ones it is given alone.
 */
import type {
  ArrangedLibrary,
  Arrangement,
  ArrangementItem,
  SavedItem,
} from './arrangement'

/**
 * A group as the editor holds it. `key` names it from the moment it is
 * made, where `id` waits for the save that stores it.
 */
export interface EditGroup {
  kind: 'group'
  key: string
  id?: number
  name: string
  libraries: number[]
}

export type EditItem = ArrangedLibrary | EditGroup

export type RowRef =
  | { kind: 'library'; id: number }
  | { kind: 'group'; key: string }

/** Slot `index` of group `group`, or of the top level when `group` is absent. */
export type Place = { group?: string; index: number }

/** The row that draws top-level item `item`. */
export const refOf = (item: EditItem): RowRef =>
  item.kind === 'library'
    ? { kind: 'library', id: item.id }
    : { kind: 'group', key: item.key }

/** A stored group's key is `g<id>`. */
export const editItems = (arrangement: Arrangement): EditItem[] =>
  arrangement.items.map((item) =>
    item.kind === 'library'
      ? { kind: 'library', id: item.id }
      : {
          kind: 'group',
          key: `g${item.id}`,
          id: item.id,
          name: item.name,
          libraries: [...item.libraries],
        },
  )

interface TakenOut {
  /** The items with the row taken out. */
  rest: EditItem[]
  /** The row, as a top-level item. */
  item: EditItem
  /** Where in `rest` the row was. */
  place: Place
  /** The group in `rest` the row was taken out of, if any. */
  within?: EditGroup
}

function takeOut(items: readonly EditItem[], row: RowRef): TakenOut {
  for (const [index, item] of items.entries()) {
    const isRow =
      item.kind === 'group'
        ? row.kind === 'group' && item.key === row.key
        : row.kind === 'library' && item.id === row.id
    if (isRow)
      return { rest: items.toSpliced(index, 1), item, place: { index } }
    if (item.kind !== 'group' || row.kind !== 'library') continue
    const inner = item.libraries.indexOf(row.id)
    if (inner < 0) continue
    const within = { ...item, libraries: item.libraries.toSpliced(inner, 1) }
    return {
      rest: items.with(index, within),
      item: { kind: 'library', id: row.id },
      place: { group: item.key, index: inner },
      within,
    }
  }
  throw new Error(`the arrangement does not hold ${JSON.stringify(row)}`)
}

/**
 * The slots of `rest` in reading order: each top-level slot, and for a
 * library, each group's slots between the top-level slots either side of it,
 * so a library steps into a group at one edge and out at the other. A group
 * is offered the top level alone, since groups do not nest.
 */
function slots(rest: readonly EditItem[], kind: RowRef['kind']): Place[] {
  const places: Place[] = []
  for (const [index, item] of rest.entries()) {
    places.push({ index })
    if (kind === 'library' && item.kind === 'group')
      for (let inner = 0; inner <= item.libraries.length; inner += 1)
        places.push({ group: item.key, index: inner })
  }
  places.push({ index: rest.length })
  return places
}

function putIn(
  rest: readonly EditItem[],
  item: EditItem,
  place: Place,
): EditItem[] {
  if (place.group === undefined) return rest.toSpliced(place.index, 0, item)
  const at = rest.findIndex(
    (one) => one.kind === 'group' && one.key === place.group,
  )
  const target = rest[at]
  if (item.kind === 'group' || target?.kind !== 'group')
    throw new Error(`${JSON.stringify(item)} cannot go in ${place.group}`)
  return rest.with(at, {
    ...target,
    libraries: target.libraries.toSpliced(place.index, 0, item.id),
  })
}

/** Every place `row` may take, its own among them: the list with it taken out. */
export const placesFor = (items: readonly EditItem[], row: RowRef): Place[] =>
  slots(takeOut(items, row).rest, row.kind)

export const placeOf = (items: readonly EditItem[], row: RowRef): Place =>
  takeOut(items, row).place

export function moveTo(
  items: readonly EditItem[],
  row: RowRef,
  place: Place,
): EditItem[] {
  const { rest, item } = takeOut(items, row)
  return putIn(rest, item, place)
}

/** `row` moved to the place next to its own, or `undefined` at an end. */
export function step(
  items: readonly EditItem[],
  row: RowRef,
  by: -1 | 1,
): EditItem[] | undefined {
  const { rest, item, place } = takeOut(items, row)
  const places = slots(rest, row.kind)
  const here = places.findIndex(
    (one) => one.group === place.group && one.index === place.index,
  )
  const next = places[here + by]
  return next === undefined ? undefined : putIn(rest, item, next)
}

/**
 * Where `row` is, in the live region's words. `names` gives a library's
 * name; a group's comes from the group.
 */
export function describePlace(
  items: readonly EditItem[],
  row: RowRef,
  names: ReadonlyMap<number, string>,
): string {
  const { rest, place, within } = takeOut(items, row)
  // The row counts among the group's libraries: it is drawn there.
  if (within !== undefined)
    return `in ${within.name}, ${place.index + 1} of ${within.libraries.length + 1}`
  const previous = rest[place.index - 1]
  if (previous === undefined) return 'top level, first'
  const name =
    previous.kind === 'group'
      ? previous.name
      : (names.get(previous.id) ?? String(previous.id))
  return `top level, after ${name}`
}

export const holds = (items: readonly EditItem[], row: RowRef): boolean =>
  items.some((item) =>
    row.kind === 'group'
      ? item.kind === 'group' && item.key === row.key
      : item.kind === 'library'
        ? item.id === row.id
        : item.libraries.includes(row.id),
  )

/**
 * The row of `items` that stands where `row` did in `from`, `row` itself
 * gone: what has taken its slot, or the row above where its list now ends
 * there, its group where that is empty. `undefined` where no row is left.
 */
export function standIn(
  from: readonly EditItem[],
  row: RowRef,
  items: readonly EditItem[],
): RowRef | undefined {
  const { group, index } = placeOf(from, row)
  const isIts = (item: EditItem) => item.kind === 'group' && item.key === group
  const within = items.find(isIts)
  if (within?.kind === 'group') {
    const id = within.libraries[index] ?? within.libraries.at(-1)
    return id === undefined ? refOf(within) : { kind: 'library', id }
  }
  const at = group === undefined ? index : from.findIndex(isIts)
  const item = items[at] ?? items.at(-1)
  return item === undefined ? undefined : refOf(item)
}

/** Group `key` gone, its libraries at the top level where it was, in order. */
export const withoutGroup = (
  items: readonly EditItem[],
  key: string,
): EditItem[] =>
  items.flatMap((item): EditItem[] =>
    item.kind === 'group' && item.key === key
      ? item.libraries.map((id) => ({ kind: 'library', id }))
      : [item],
  )

/** A new empty group at the top level's end, without an id until it is saved. */
export const withNewGroup = (
  items: readonly EditItem[],
  name: string,
  key: string,
): EditItem[] => [...items, { kind: 'group', key, name, libraries: [] }]

export const renamed = (
  items: readonly EditItem[],
  key: string,
  name: string,
): EditItem[] =>
  items.map((item) =>
    item.kind === 'group' && item.key === key ? { ...item, name } : item,
  )

/**
 * What a move or an edit changes, leaving out the ids an answer fills in:
 * two lists of one shape draw the same rows in the same places.
 */
export const shapeOf = (items: readonly EditItem[]): string =>
  JSON.stringify(
    items.map((item) =>
      item.kind === 'library' ? item.id : [item.key, item.name, item.libraries],
    ),
  )

/**
 * Whether `arrangement` is what a save of `sent` would have stored: the
 * same rows, whatever ids the new groups were given.
 */
export function isStored(
  sent: readonly EditItem[],
  arrangement: Arrangement,
): boolean {
  const rows = (items: readonly (EditItem | ArrangementItem)[]) =>
    JSON.stringify(
      items.map((item) =>
        item.kind === 'library' ? item.id : [item.name, item.libraries],
      ),
    )
  return rows(sent) === rows(arrangement.items)
}

/** The items as a save sends them: no keys, and a new group without an id. */
export const toSave = (items: readonly EditItem[]): SavedItem[] =>
  items.map((item) =>
    item.kind === 'library'
      ? { kind: 'library', id: item.id }
      : {
          kind: 'group',
          ...(item.id === undefined ? {} : { id: item.id }),
          name: item.name,
          libraries: [...item.libraries],
        },
  )

/**
 * The ids an accepted save gave the groups `sent` without one, by key. The
 * answer carries no keys, but the server keeps a save's order and gives each
 * id-less group a new id, so the n-th id-less group sent is the n-th answered
 * group whose id `sent` did not hold.
 */
export function adoptIds(
  sent: readonly EditItem[],
  answer: Arrangement,
): Map<string, number> {
  const held = new Set<number>()
  const keys: string[] = []
  for (const item of sent) {
    if (item.kind !== 'group') continue
    if (item.id === undefined) keys.push(item.key)
    else held.add(item.id)
  }
  const fresh = answer.items.flatMap((item) =>
    item.kind === 'group' && !held.has(item.id) ? [item.id] : [],
  )
  return new Map(fresh.slice(0, keys.length).map((id, n) => [keys[n], id]))
}
