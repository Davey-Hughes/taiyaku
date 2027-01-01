/**
 * Notes changed and not yet saved, kept in this browser until they are, and
 * laid back when the work's notes are next read here (O1048, O1074).
 *
 * Kept as they change rather than as the page is left, since in WebKit a page
 * can close itself with neither `pagehide` nor `visibilitychange`. The comic
 * reader also sends them then (`useFlushOnHide`), but the browser may drop that
 * request with the page. The book reader does not: a write that hangs holds the
 * later ones back.
 */
import {
  type Note,
  type Region,
  saysTheSame,
  withNote,
  withoutNote,
} from './notes'

/**
 * One note's unsaved change. `was` is each copy of it the server may hold: as
 * last stored, and as sent since with no answer. None, and the note is new.
 * `now` is the note as changed, or absent where it is deleted. `out` is there
 * while writes have no answer: the tags they went against, when the last one
 * went, and whether one of them left the note out.
 */
export interface Unsaved {
  was?: Note[]
  now?: Note
  out?: { tags: string[]; at: number; without: boolean }
}

/** A write with no answer: its notes, the tag it went against, and when it went. */
export interface Sent {
  notes: Note[]
  tag: string
  at: number
  /** Whether an opening before this one sent it, or can still send it. */
  before?: boolean
}

/**
 * How long a write with no answer may still land. The page that sent it gives
 * it up after `NOTES_ANSWER_MS`; this leaves room for a slow server.
 */
export const LANDS_WITHIN_MS = 60_000

/**
 * What `mine` changes of the notes as `stored`, or as each write `sent` since
 * had them: one that has not answered may have landed, so a note that is back
 * to what is stored is still a change from a write that changed it or left it out.
 */
export function unsavedBetween(
  stored: Note[],
  mine: Note[],
  sent: Sent[] = [],
): Unsaved[] {
  const copies = new Map(stored.map((note) => [note.id, [note]]))
  const held = new Set(mine.map((note) => note.id))
  // Asked for every note as each letter is typed, and a write that fails adds
  // to `sent`, so the ids are gathered once.
  const idsOf = (notes: Note[]) => new Set(notes.map((note) => note.id))
  const saved = idsOf(stored)
  const written = sent.map(({ notes }) => idsOf(notes))
  const without = (id: string) => written.some((ids) => !ids.has(id))
  const tags = [...new Set(sent.map(({ tag }) => tag))]
  const at = Math.max(...sent.map((write) => write.at))
  const out = (id: string) =>
    sent.length > 0 ? { out: { tags, at, without: without(id) } } : {}
  for (const note of sent.flatMap(({ notes }) => notes)) {
    const others = copies.get(note.id) ?? []
    if (others.some((other) => saysTheSame(other, note))) continue
    copies.set(note.id, [...others, note])
  }
  return [
    ...mine.flatMap((now) => {
      const was = copies.get(now.id)
      if (!was) return [{ now, ...out(now.id) }]
      const settled =
        saved.has(now.id) &&
        !without(now.id) &&
        was.every((note) => saysTheSame(note, now))
      return settled ? [] : [{ was, now, ...out(now.id) }]
    }),
    ...[...copies].flatMap(([id, was]) =>
      held.has(id) ? [] : [{ was, ...out(id) }],
    ),
  ]
}

/**
 * The writes behind `unsaved` that may still land on the notes as `read` under
 * `tag`. The server takes a write only against the tag it went with, so once
 * the notes have another, each of them has landed or never will. While one may,
 * what it would undo has to stay kept, though the notes read look right.
 */
export function stillOut(
  read: Note[],
  tag: string | undefined,
  unsaved: Unsaved[],
): Sent[] {
  return unsaved.flatMap(({ was = [], now, out }) => {
    const id = now?.id ?? was[0]?.id
    if (!out || !id || tag === undefined || !out.tags.includes(tag)) return []
    if (Date.now() - out.at >= LANDS_WITHIN_MS) return []
    return [
      ...was.map((note) => withNote(read, note)),
      ...(out.without ? [withoutNote(read, id)] : []),
    ].map((notes) => ({ notes, tag, at: out.at, before: true }))
  })
}

/** What of a note is changed by hand, each apart from the others. */
type Field = 'body' | 'color' | 'region'

const sameRegion = (a: Region | undefined, b: Region | undefined) =>
  a?.x === b?.x && a?.y === b?.y && a?.w === b?.w && a?.h === b?.h

const agree = (field: Field, a: Note, b: Note) =>
  field === 'region' ? sameRegion(a.region, b.region) : a[field] === b[field]

/**
 * `there` with the region `now` has. A note whose page is gone goes to the page
 * the region was marked on, as it did when it was marked; any other is on that
 * page already, by the server's own word for it, which is the fresher.
 */
function withRegion(there: Note, now: Note): Note {
  if (!there.stale) return { ...there, region: now.region }
  const { stale: _gone, ...kept } = there
  return { ...kept, region: now.region, at: now.at }
}

/**
 * The notes as just read, with the unsaved changes laid over them. They can be
 * days old, so a note another device has changed since takes only what was
 * changed here: its words, its colour, its region, or more than one. Where both
 * devices changed the same one, the later stands, and `overruled` says that
 * words from here did not.
 */
export function layUnsaved(
  read: Note[],
  unsaved: Unsaved[],
): { notes: Note[]; overruled: boolean } {
  let notes = read
  let overruled = false
  for (const { was = [], now } of unsaved) {
    const id = now?.id ?? was[0]?.id
    const there = notes.find((note) => note.id === id)
    if (!there) {
      if (now) notes = withNote(notes, now)
      continue
    }
    const untouched = was.some((note) => saysTheSame(there, note))
    if (!now) {
      if (untouched) notes = withoutNote(notes, there.id)
      continue
    }
    if (saysTheSame(there, now)) continue
    const later = Date.parse(now.updated) >= Date.parse(there.updated)
    const changed = (field: Field) =>
      was.length === 0 || was.some((note) => !agree(field, note, now))
    const here = (field: Field) => {
      if (untouched || agree(field, now, there)) return true
      if (!changed(field)) return false
      return later || was.some((note) => agree(field, note, there))
    }
    const [body, color, region] = [here('body'), here('color'), here('region')]
    if (!body && changed('body')) overruled = true
    if (!body && !color && !region) continue
    notes = withNote(notes, {
      ...(region && !agree('region', now, there)
        ? withRegion(there, now)
        : there),
      body: body ? now.body : there.body,
      color: color ? now.color : there.color,
      updated: untouched || later ? now.updated : there.updated,
    })
  }
  return { notes, overruled }
}

/** Beside `prefs.ts`'s namespace rather than in it: these are not preferences. */
const PREFIX = 'taiyaku.unsaved-notes.'

/**
 * Where one opening of a work keeps its unsaved notes. Each has a place of its
 * own, or a second tab on the book would clear what the first had kept as its
 * own notes are saved. The work comes last, since its name can hold a dot.
 */
export const unsavedKey = (account: number, opening: string, work: string) =>
  `${PREFIX}${account}.${opening}.${work}`

/** The accounts nothing is kept for: demo visitors who have left (`visitorNotes.ts`). */
const left = new Set<number>()

/**
 * Clear every opening's unsaved notes for `account`, and keep no more: a write
 * still out as its reader closes would otherwise keep what it left unsaved.
 */
export function forgetUnsaved(account: number): void {
  left.add(account)
  const theirs = `${PREFIX}${account}.`
  try {
    for (const key of Object.keys(localStorage)) {
      if (key.startsWith(theirs)) localStorage.removeItem(key)
    }
  } catch {
    // A browser that refuses its storage has kept nothing to clear.
  }
}

/** Keep for `account` again: a demo closed and opened again lets a visitor back in. */
export function takeUnsaved(account: number): void {
  left.delete(account)
}

/**
 * Keep `unsaved` at `key`, or clear it where there is none. False where the
 * browser refused, or the account has left.
 */
export function keepUnsaved(key: string, unsaved: Unsaved[]): boolean {
  if (left.has(Number.parseInt(key.slice(PREFIX.length), 10))) return false
  try {
    if (unsaved.length === 0) localStorage.removeItem(key)
    else localStorage.setItem(key, JSON.stringify(unsaved))
    return true
  } catch (why) {
    console.warn('unsaved notes could not be kept in this browser', why)
    return false
  }
}

/** Every opening's unsaved notes for `account`'s copy of `work`, by key. */
export function keptUnsaved(
  account: number,
  work: string,
): Map<string, Unsaved[]> {
  const kept = new Map<string, Unsaved[]>()
  const mine = `${PREFIX}${account}.`
  try {
    for (let i = 0; i < localStorage.length; i++) {
      const key = localStorage.key(i)
      if (!key?.startsWith(mine)) continue
      const [, ...named] = key.slice(mine.length).split('.')
      if (named.join('.') !== work) continue
      kept.set(key, readUnsaved(localStorage.getItem(key)))
    }
  } catch {
    // A browser that refuses its storage has kept nothing to lay back.
  }
  return kept
}

/** An entry as kept, less whatever is not a note's change. */
function readUnsaved(raw: string | null): Unsaved[] {
  try {
    const entry: unknown = JSON.parse(raw ?? '[]')
    return Array.isArray(entry) ? entry.filter(isUnsaved) : []
  } catch {
    return []
  }
}

const isNote = (v: unknown): boolean =>
  typeof v === 'object' &&
  v !== null &&
  ['id', 'edition', 'body', 'updated'].every(
    (field) => typeof (v as Record<string, unknown>)[field] === 'string',
  )

function isOut(v: unknown): boolean {
  if (typeof v !== 'object' || v === null) return false
  const { tags, at, without } = v as Record<string, unknown>
  return (
    Array.isArray(tags) &&
    tags.every((tag) => typeof tag === 'string') &&
    typeof at === 'number' &&
    typeof without === 'boolean'
  )
}

function isUnsaved(v: unknown): v is Unsaved {
  if (typeof v !== 'object' || v === null) return false
  const { was = [], now, out } = v as Record<string, unknown>
  if (!Array.isArray(was) || !was.every(isNote)) return false
  if (out !== undefined && !isOut(out)) return false
  return now === undefined ? was.length > 0 : isNote(now)
}

/** Over which the tabs of one browser ask each other what they hold. */
const CHANNEL = 'taiyaku.unsaved-notes'

/**
 * How long the open tabs have to answer. Waited only where something is kept,
 * and while the notes are being read.
 */
export const HELD_ANSWER_MS = 300

function channel(): BroadcastChannel | undefined {
  try {
    return new BroadcastChannel(CHANNEL)
  } catch {
    return undefined
  }
}

/** Answer for what is kept at `key` as an open book's own, until called off. */
export function holdUnsaved(key: string): () => void {
  const tabs = channel()
  if (!tabs) return () => undefined
  tabs.onmessage = ({ data }) => {
    if (data?.asks === true) tabs.postMessage({ holds: key })
  }
  return () => tabs.close()
}

/**
 * The keys that open books answer for. What such a tab keeps is still being
 * typed there: laid back and saved here, words taken out again or a note
 * deleted there would come back. A tab the browser has suspended does not
 * answer, and is taken for gone.
 */
export async function heldUnsaved(): Promise<Set<string>> {
  const held = new Set<string>()
  const tabs = channel()
  if (!tabs) return held
  tabs.onmessage = ({ data }) => {
    if (typeof data?.holds === 'string') held.add(data.holds)
  }
  tabs.postMessage({ asks: true })
  await new Promise((resolve) => setTimeout(resolve, HELD_ANSWER_MS))
  tabs.close()
  return held
}
