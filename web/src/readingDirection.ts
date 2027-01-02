/**
 * The reading directions this account chose, for a library, a series or a
 * book in no series (the spec `2026-12-31-web-reading-direction-design.md`):
 * what is stored, and the queue that saves a choice. The wire shapes are
 * `docs/contracts/reading-direction.json`'s, and docs/guide/server.md,
 * "Account reading direction", states how a client writes.
 *
 * One `PUT` is out at a time. A choice made for a target meanwhile waits,
 * the latest alone. A waiting save is lost when the tab closes, since only
 * the request already out is kept alive.
 */
import { getJson, request, Unauthenticated } from './api'
import type { Direction } from './modules/direction'
import { READING_DIRECTIONS } from './pageReads'
import { entryOf, invalidate, readNow, writeRead } from './reads'

export { parseDirection } from './modules/direction'

export type DirectionTarget =
  | { kind: 'library'; id: number }
  | { kind: 'series'; id: number }
  | { kind: 'work'; slug: string }

/** What the reader says of a choice made in it that was not saved. */
export const directionNotSaved = ({ kind }: DirectionTarget): string =>
  `Reading direction not saved. This ${kind === 'work' ? 'book' : kind} stays as you set it until you reload the page.`

export interface DirectionEntry {
  target: DirectionTarget | { kind: 'global' }
  /** `null` for a choice that was made and then cleared. */
  direction: Direction | null
  revision: number
}

export interface DirectionSnapshot {
  user_id: number
  entries: DirectionEntry[]
}

const ADDRESS = '/api/me/reading-direction'

export const readingDirections = (isResponseCurrent?: () => boolean) =>
  getJson<DirectionSnapshot>(ADDRESS, isResponseCurrent)

/** A choice whose save is waiting, out or failed. */
interface Choice {
  readonly target: DirectionTarget
  /** Changed in place while the choice waits: the one sent is the latest. */
  direction: Direction | null
  failed: boolean
  readonly stored: Promise<boolean>
  readonly settle: (stored: boolean) => void
}

/** Each target's newest choice, a failed one too, until it is stored. */
const unsaved = new Map<string, Choice>()
/** The choices not sent yet, in the order their targets go. */
const waiting = new Map<string, Choice>()
let out: Choice | undefined

/** Each target's last stored choice, and what `answers` came to with it. */
const landed = new Map<
  string,
  { readonly direction: Direction | null; readonly at: number }
>()
/**
 * How often a target's choice has been made, stored, failed or forgotten.
 * What a control draws from: a choice is changed in place.
 */
let changes = 0
const listeners = new Set<() => void>()

/** Saves answered so far: stored or failed. */
let answers = 0
/** The first mark that is this account's; an earlier one matches no landing. */
let firstMark = 0

/**
 * How long a save may go unanswered before it counts as lost, and the read
 * that then tells whether it was stored before it counts as failed, so that
 * one the network holds open does not hold the queue; `NOTES_ANSWER_MS` says
 * why so long.
 */
const ANSWER_MS = 15_000

/**
 * This page load's name to the server, which takes a writer's sequences only
 * upwards. Kept in memory alone: a reload starts a queue of its own.
 */
let writer: string | undefined
let sequence = 0

/**
 * A version 4 UUID. Not `crypto.randomUUID`, which a page on a plain-http
 * origin does not have.
 */
function newWriter(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16))
  bytes[6] = (bytes[6] & 0x0f) | 0x40
  bytes[8] = (bytes[8] & 0x3f) | 0x80
  const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0'))
  return [
    hex.slice(0, 4),
    hex.slice(4, 6),
    hex.slice(6, 8),
    hex.slice(8, 10),
    hex.slice(10),
  ]
    .map((part) => part.join(''))
    .join('-')
}

const keyOf = (target: DirectionEntry['target']): string => {
  if (target.kind === 'global') return target.kind
  return `${target.kind} ${target.kind === 'work' ? target.slug : target.id}`
}

/** Calls `listener` at each change of a target's choice, until unsubscribed. */
export function subscribeDirections(listener: () => void): () => void {
  listeners.add(listener)
  return () => {
    listeners.delete(listener)
  }
}

/** A value that moves at each change `subscribeDirections` tells of. */
export const directionChanges = (): number => changes

/** The direction `snapshot` holds for the target of `key`. */
const storedIn = (snapshot: DirectionSnapshot, key: string) =>
  snapshot.entries.find((entry) => keyOf(entry.target) === key)?.direction ??
  null

function changed(): void {
  changes += 1
  for (const listener of listeners) listener()
}

/**
 * What a control for `target` draws: the direction chosen for it, `null`
 * where none is, and whether to say that the newest choice was not saved. A
 * choice whose save is still out wins over `snapshot`; a failed one does not.
 * A save that counts as failed may have been stored all the same, so one
 * `snapshot` holds is not said to have failed.
 */
export function choiceFor(
  snapshot: DirectionSnapshot,
  target: DirectionTarget,
): { direction: Direction | null; notSaved: boolean } {
  const key = keyOf(target)
  const choice = unsaved.get(key)
  if (choice !== undefined && !choice.failed)
    return { direction: choice.direction, notSaved: false }
  const direction = storedIn(snapshot, key)
  return {
    direction,
    notSaved: choice !== undefined && choice.direction !== direction,
  }
}

/**
 * Saves `direction` for `target`, `null` clearing the choice made there. The
 * answer is `true` once it is stored and `false` when it was not; it never
 * rejects. A choice replaced while it waited answers as its replacement does.
 */
export function saveDirection(
  target: DirectionTarget,
  direction: Direction | null,
): Promise<boolean> {
  const key = keyOf(target)
  const replaced = waiting.get(key)
  if (replaced !== undefined) {
    replaced.direction = direction
    changed()
    return replaced.stored
  }
  let settle!: Choice['settle']
  const stored = new Promise<boolean>((resolve) => {
    settle = resolve
  })
  const choice: Choice = {
    target,
    direction,
    failed: false,
    stored,
    settle,
  }
  waiting.set(key, choice)
  unsaved.set(key, choice)
  sendNext()
  changed()
  return stored
}

/**
 * A counter that moves as each save is answered. Taken before a book is asked
 * for, it tells `unsavedDirection` which choices the answer may be too old to
 * hold.
 */
export const directionMark = (): number => answers

/**
 * The choice for `target` whose save is out or failed, `null` if it clears
 * the target, and `undefined` where there is none. With `since`, a
 * `directionMark`, also one stored after it: the server may have worked out an
 * answer to a request sent by then before it stored the choice.
 */
export function unsavedDirection(
  target: DirectionTarget,
  since?: number,
): Direction | null | undefined {
  const key = keyOf(target)
  const choice = unsaved.get(key)
  if (choice !== undefined) return choice.direction
  if (since === undefined || since < firstMark) return undefined
  const last = landed.get(key)
  return last !== undefined && last.at > since ? last.direction : undefined
}

/**
 * What `saveDirection` answered for the newest choice for `target`, where its
 * save is waiting, out or failed: for a book opened by that choice to tell of
 * a failure, the reader it was made in being gone.
 */
export const unsavedSave = (
  target: DirectionTarget,
): Promise<boolean> | undefined => unsaved.get(keyOf(target))?.stored

/**
 * Ends the queue as its account signs out (`Gate.tsx`'s `signOut`): a save
 * left waiting would go under the next account's session, and a choice left
 * unsaved would turn that account's books.
 */
export function forgetDirectionSaves(): void {
  const dropped = [...waiting.values()]
  waiting.clear()
  unsaved.clear()
  landed.clear()
  // Moved past every mark taken so far, so none is the next account's.
  answers += 1
  firstMark = answers
  out = undefined
  changed()
  for (const choice of dropped) choice.settle(false)
}

function sendNext(): void {
  if (out !== undefined) return
  const [next] = waiting
  if (next === undefined) return
  const [key, choice] = next
  waiting.delete(key)
  out = choice
  void send(choice).then((outcome) => {
    answered(key, choice, outcome)
    choice.settle(outcome === 'stored' || outcome === 'found')
  })
}

/**
 * What a proxy answers for a server it had no answer from, or none in time:
 * the server may have stored the save all the same.
 */
const NO_ANSWER: readonly number[] = [502, 503, 504]

/**
 * `lost` is a save with no answer, or `NO_ANSWER`'s, which may have been
 * stored all the same, and `found` one that the choices, read again, show was.
 */
type Outcome = 'stored' | 'found' | 'refused' | 'lost'

/**
 * Sends `choice`, and once more unchanged where the first request is lost:
 * the server passes over a sequence it has seen. A refusal is final. Where
 * both are lost, the choices read again tell whether it was stored.
 */
async function send(choice: Choice): Promise<Outcome> {
  writer ??= newWriter()
  sequence += 1
  const init: RequestInit = {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      target: choice.target,
      direction: choice.direction,
      seed: false,
      writer,
      sequence,
    }),
    // A tab closed straight after the choice still saves it.
    keepalive: true,
  }
  // A 401 to a save from before a sign-out must not sign out the next account.
  const current = () => out === choice
  const put = async (): Promise<Outcome> => {
    const giveUp = new AbortController()
    const timer = setTimeout(() => giveUp.abort(), ANSWER_MS)
    try {
      const sent = { ...init, signal: giveUp.signal }
      const res = await request(ADDRESS, sent, current)
      if (res.ok) return 'stored'
      return NO_ANSWER.includes(res.status) ? 'lost' : 'refused'
    } catch (why) {
      return why instanceof Unauthenticated ? 'refused' : 'lost'
    } finally {
      clearTimeout(timer)
    }
  }
  const first = await put()
  // Signed out since, a second request would carry the next account's session.
  if (first !== 'lost' || !current()) return first
  // A refusal of the second does not say that the first was not stored.
  if ((await put()) === 'stored') return 'stored'
  return current() && (await heldByServer(choice)) && current()
    ? 'found'
    : 'lost'
}

/**
 * Whether the server holds `choice`, from a read of its own: no page may be
 * drawing the choices, and one already out may be from before the save. No
 * answer in `ANSWER_MS` counts as a failed read, which says that it does not.
 */
async function heldByServer({ target, direction }: Choice): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined
  const late = new Promise<undefined>((resolve) => {
    timer = setTimeout(() => resolve(undefined), ANSWER_MS)
  })
  try {
    const snapshot = await Promise.race([readNow(READING_DIRECTIONS), late])
    return (
      snapshot !== undefined && storedIn(snapshot, keyOf(target)) === direction
    )
  } catch {
    return false
  } finally {
    clearTimeout(timer)
  }
}

/** Takes in the answer to `choice`, unless its account has signed out. */
function answered(key: string, choice: Choice, outcome: Outcome): void {
  if (out !== choice) return
  out = undefined
  answers += 1
  if (outcome === 'stored' || outcome === 'found') {
    landed.set(key, { direction: choice.direction, at: answers })
    if (unsaved.get(key) === choice) unsaved.delete(key)
    // One found is in the choices just read.
    if (outcome === 'stored') keepStored(key, choice)
  } else {
    choice.failed = true
  }
  changed()
  sendNext()
}

/**
 * Lays a stored `choice` over the choices kept, then reads them again:
 * without it a control would show the choice from before until that read
 * lands. The revision is a guess the read corrects.
 */
function keepStored(key: string, { target, direction }: Choice): void {
  const kept = entryOf(READING_DIRECTIONS)?.answer
  if (kept !== undefined) {
    const before = kept.entries.find((entry) => keyOf(entry.target) === key)
    writeRead(READING_DIRECTIONS, {
      ...kept,
      entries: [
        ...kept.entries.filter((entry) => entry !== before),
        { target, direction, revision: (before?.revision ?? 0) + 1 },
      ],
    })
  }
  void invalidate(READING_DIRECTIONS)
}
