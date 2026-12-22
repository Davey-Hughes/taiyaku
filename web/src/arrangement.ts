/**
 * Each account's arrangement of the libraries it sees: named groups, and one
 * order for the groups and the libraries in no group
 * (`docs/superpowers/specs/2026-12-18-library-groups-design.md`). The wire
 * shapes, the answers and the save rules are
 * `docs/contracts/library-arrangement.json`'s, which the server's tests
 * load as this module's do.
 */
import { getJson, request } from './api'
import type { LibraryEntry, LibraryStatus, Narrow } from './library'

export interface ArrangedGroup {
  kind: 'group'
  id: number
  name: string
  libraries: number[]
}

export interface ArrangedLibrary {
  kind: 'library'
  id: number
}

export type ArrangementItem = ArrangedGroup | ArrangedLibrary

/** Revision 0 is an account that has never saved one. */
export interface Arrangement {
  revision: number
  items: ArrangementItem[]
}

/** An item of a save: a new group is sent without an `id`. */
export type SavedItem =
  | ArrangedLibrary
  | (Omit<ArrangedGroup, 'id'> & { id?: number })

/**
 * A save's answer: stored, refused as made from an older arrangement than
 * `arrangement` (409), or refused for breaking a rule, in the server's words
 * (400).
 */
export type SaveOutcome =
  | { kind: 'saved'; arrangement: Arrangement }
  | { kind: 'conflict'; arrangement: Arrangement }
  | { kind: 'refused'; message: string }

const ADDRESS = '/api/me/library-arrangement'

export const libraryArrangement = () => getJson<Arrangement>(ADDRESS)

/**
 * Stores `items` as this account's whole arrangement, made from revision
 * `base`. Sent through `request` rather than `sendJson`, which throws on
 * every non-2xx: a 409's body is the arrangement to draw instead, and a 400's
 * is the sentence to show.
 */
export async function saveArrangement(
  base: number,
  items: SavedItem[],
): Promise<SaveOutcome> {
  const res = await request(ADDRESS, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ base, items }),
  })
  if (res.status === 200)
    return { kind: 'saved', arrangement: (await res.json()) as Arrangement }
  if (res.status === 409)
    return { kind: 'conflict', arrangement: (await res.json()) as Arrangement }
  if (res.status === 400) return { kind: 'refused', message: await res.text() }
  throw new Error(`${ADDRESS}: ${res.status} ${await res.text()}`)
}

export type SidebarRow =
  | { kind: 'library'; library: LibraryEntry; afterGroup: boolean }
  | { kind: 'group'; id: number; name: string; libraries: LibraryEntry[] }

/**
 * The sidebar's rows: `arrangement`'s order over `libraries`, the ones the
 * account sees. An id `libraries` does not list is left out, and so is a
 * group left with no library, which the status keeps (an empty group, or one
 * whose libraries are all hidden). A library placed twice is drawn at its
 * first place, and one the arrangement does not place comes last, in
 * `libraries`' order, so every listed library is drawn once whatever the
 * arrangement holds. `afterGroup` marks a top-level library drawn straight
 * after a group.
 */
export function sidebarRows(
  libraries: readonly LibraryEntry[],
  arrangement: readonly ArrangementItem[] | undefined,
): SidebarRow[] {
  const listed = new Map(libraries.map((library) => [library.id, library]))
  const drawn = new Set<number>()
  const take = (id: number): LibraryEntry | undefined => {
    const library = listed.get(id)
    if (library === undefined || drawn.has(id)) return undefined
    drawn.add(id)
    return library
  }
  const rows: SidebarRow[] = []
  const atTop = (library: LibraryEntry) =>
    rows.push({
      kind: 'library',
      library,
      afterGroup: rows.at(-1)?.kind === 'group',
    })
  for (const item of arrangement ?? []) {
    if (item.kind === 'library') {
      const library = take(item.id)
      if (library !== undefined) atTop(library)
      continue
    }
    const inside = item.libraries.flatMap((id) => take(id) ?? [])
    if (inside.length > 0)
      rows.push({
        kind: 'group',
        id: item.id,
        name: item.name,
        libraries: inside,
      })
  }
  for (const library of libraries) {
    if (take(library.id) !== undefined) atTop(library)
  }
  return rows
}

/** Group `id` as `sidebarRows` draws it, or `undefined` where it draws none. */
export function groupOf(
  libraries: readonly LibraryEntry[],
  arrangement: readonly ArrangementItem[] | undefined,
  id: number,
): { id: number; name: string; libraries: LibraryEntry[] } | undefined {
  for (const row of sidebarRows(libraries, arrangement)) {
    if (row.kind === 'group' && row.id === id)
      return { id: row.id, name: row.name, libraries: row.libraries }
  }
  return undefined
}

/**
 * What `narrow` names in `status`, with the name its page goes by: a
 * library's own entry, or a group's libraries as the sidebar draws the group
 * (`groupOf`). `undefined` where the status lists no such library, or the
 * sidebar draws no such group: one the status does not list, or one holding
 * no library this account sees.
 */
export function narrowedIn(
  status: LibraryStatus,
  narrow: Narrow,
): { name: string; libraries: LibraryEntry[] } | undefined {
  if ('group' in narrow)
    return groupOf(status.libraries, status.arrangement, narrow.group)
  const entry = status.libraries.find((l) => l.id === narrow.library)
  return entry === undefined
    ? undefined
    : { name: entry.name, libraries: [entry] }
}

/** The most characters (code points) a group's name holds once trimmed. */
export const GROUP_NAME_LIMIT = 100

/** The most groups one save holds. */
export const GROUP_LIMIT = 1000

/**
 * `name` as the server stores it: stripped of Unicode White_Space at both
 * ends, Rust's `str::trim`. JavaScript's `trim` strips U+FEFF, which the
 * server keeps, and keeps U+0085, which it strips.
 */
export const trimName = (name: string) =>
  name.replace(/^\p{White_Space}+|\p{White_Space}+$/gu, '')

/** `name` with ASCII letters alone lowered, as two names are compared. */
const folded = (name: string) =>
  name.replace(/[A-Z]/g, (letter) => letter.toLowerCase())

/** The name rules, asked of `trimmed` with `clash` the other name it meets. */
function nameRefusal(
  trimmed: string,
  clash: string | undefined,
): string | undefined {
  if (trimmed === '') return 'a group needs a name'
  // Counted in code points, as the server counts `char`s: `.length` would
  // count a character outside the Basic Multilingual Plane twice.
  if ([...trimmed].length > GROUP_NAME_LIMIT)
    return `a group name is at most ${GROUP_NAME_LIMIT} characters`
  if (clash !== undefined) return `a group is already called \`${clash}\``
  return undefined
}

/**
 * The server's sentence refusing `name` for a group beside the groups called
 * `others`, or `undefined`. Two names clash under ASCII case folding alone,
 * so `Äpfel` and `äpfel` are two names; the sentence names the other as
 * stored.
 */
export function groupNameRefusal(
  name: string,
  others: readonly string[],
): string | undefined {
  const trimmed = trimName(name)
  const key = folded(trimmed)
  return nameRefusal(
    trimmed,
    others.map(trimName).find((other) => folded(other) === key),
  )
}

/**
 * The 400 the server would answer `items` with, or `undefined`: the rules
 * a save keeps of its own, asked item by item in the server's order, so the
 * first item that breaks one answers. It cannot know a `no group {id}`,
 * which reads the store.
 */
export function saveRefusal(items: readonly SavedItem[]): string | undefined {
  const placed = new Set<number>()
  const place = (library: number) => {
    if (placed.has(library))
      return `library ${library} is placed more than once`
    placed.add(library)
    return undefined
  }
  const ids = new Set<number>()
  const names = new Map<string, string>()
  let groups = 0
  for (const item of items) {
    if (item.kind === 'library') {
      const refusal = place(item.id)
      if (refusal !== undefined) return refusal
      continue
    }
    groups += 1
    if (groups > GROUP_LIMIT)
      return `an arrangement holds at most ${GROUP_LIMIT} groups`
    if (item.id !== undefined) {
      if (ids.has(item.id)) return `group ${item.id} is listed more than once`
      ids.add(item.id)
    }
    const trimmed = trimName(item.name)
    const key = folded(trimmed)
    const refusal = nameRefusal(trimmed, names.get(key))
    if (refusal !== undefined) return refusal
    names.set(key, trimmed)
    for (const library of item.libraries) {
      const refusal = place(library)
      if (refusal !== undefined) return refusal
    }
  }
  return undefined
}
