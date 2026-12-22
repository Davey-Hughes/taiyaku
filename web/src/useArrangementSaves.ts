/**
 * The saves of Account → Libraries (`LibraryArrangement.tsx`): the
 * arrangement the editor draws, and the queue that stores it
 * (`docs/superpowers/specs/2026-12-18-library-groups-design.md`, "Editor"
 * under "Web"). One `PUT` is out at a time. What is committed meanwhile
 * waits, the latest alone, and goes once the answer lands, made from that
 * answer's revision, so the editor's own quick edits never meet as a
 * conflict.
 */
import { useCallback, useEffect, useState } from 'react'
import {
  type Arrangement,
  type SaveOutcome,
  saveArrangement,
} from './arrangement'
import {
  adoptIds,
  type EditItem,
  isStored,
  shapeOf,
  toSave,
} from './arrangementEdit'
import {
  groupViewReads,
  LIBRARY_ARRANGEMENT,
  LIBRARY_STATUS,
} from './pageReads'
import { entryOf, invalidate, writeRead } from './reads'

/**
 * What the editor's status line says of the saves: nothing yet, one out,
 * the last stored, a conflict drawn as what is current, or a refusal or a
 * failure, with the server's sentence where it gave one.
 */
export type SaveStatus =
  | 'idle'
  | 'saving'
  | 'saved'
  | 'changed-elsewhere'
  | { notSaved: string | undefined }

/**
 * `arrangement` as the editor holds it, each group under the key `kept`
 * holds for its id, or `g<id>`. A group made here keeps the key it was made
 * with once it is stored, so its row is the same element before and after,
 * and the answer moves nothing on the page.
 */
function keyed(
  arrangement: Arrangement,
  kept: readonly EditItem[],
): EditItem[] {
  const keys = new Map<number, string>()
  for (const item of kept)
    if (item.kind === 'group' && item.id !== undefined)
      keys.set(item.id, item.key)
  return arrangement.items.map((item) =>
    item.kind === 'library'
      ? { kind: 'library', id: item.id }
      : {
          kind: 'group',
          key: keys.get(item.id) ?? `g${item.id}`,
          id: item.id,
          name: item.name,
          libraries: [...item.libraries],
        },
  )
}

/** `items`, a group with no id given the one an answer gave its key. */
const withIds = (
  items: readonly EditItem[],
  ids: ReadonlyMap<string, number>,
): EditItem[] =>
  items.map((item) => {
    const id = item.kind === 'group' ? ids.get(item.key) : undefined
    return item.kind === 'group' && item.id === undefined && id !== undefined
      ? { ...item, id }
      : item
  })

type Draw = (items: EditItem[], status?: SaveStatus) => void

/** Which sign-in this tab's queues belong to. */
let signedIn = 0

/**
 * Ends every queue as its account signs out (`Gate.tsx`'s `signOut`). A
 * queue outlives its page while a save is out, and one left going would
 * send that account's waiting save under the next account's session, and
 * keep its arrangement as the next one's.
 */
export function forgetArrangementSaves(): void {
  signedIn += 1
}

/** The queue, one per editor, outside React so its answers need no render. */
class Saves {
  private readonly account = signedIn
  /** The revision the next save is made from. */
  private revision: number
  /** What the server last stored, drawn again when a save fails. */
  private stored: EditItem[]
  /** What is drawn: what each answer keeps its groups' keys from. */
  private latest: EditItem[]
  private out = false
  private waiting: EditItem[] | undefined
  /** A save whose answer was lost, where no edit was dropped with it or since. */
  private lost: EditItem[] | undefined
  /** The ids answers gave the groups made here, by key. */
  private readonly ids = new Map<string, number>()
  private readonly draw: Draw

  constructor(initial: Arrangement, draw: Draw) {
    this.draw = draw
    this.revision = initial.revision
    this.stored = keyed(initial, [])
    this.latest = this.stored
  }

  get items(): EditItem[] {
    return this.latest
  }

  /**
   * `next`, made from the rows of `from`. An answer changes what is held
   * a moment before React draws it, and an edit of the rows it replaced,
   * sent on its revision, would undo another device's: that edit is dropped.
   */
  commit(next: EditItem[], from: readonly EditItem[]): void {
    if (shapeOf(from) !== shapeOf(this.latest)) {
      this.lost = undefined
      this.draw(this.latest, 'changed-elsewhere')
      return
    }
    this.latest = next
    this.draw(next, 'saving')
    if (this.out) this.waiting = next
    else this.send(next)
  }

  /**
   * An arrangement read since, drawn while nothing is out unless it is older
   * than the one held: another device's save, a library added or taken away,
   * which changes no revision, or the save whose answer was lost.
   */
  read(arrangement: Arrangement): void {
    if (this.out || arrangement.revision < this.revision) return
    this.revision = arrangement.revision
    this.stored = keyed(arrangement, this.latest)
    this.latest = this.stored
    const found = this.lost !== undefined && isStored(this.lost, arrangement)
    this.draw(this.stored, found ? 'saved' : undefined)
  }

  private send(next: EditItem[]): void {
    this.out = true
    this.lost = undefined
    const sent = withIds(next, this.ids)
    saveArrangement(this.revision, toSave(sent)).then(
      (outcome) => this.answered(sent, outcome),
      () => this.failed(sent),
    )
  }

  private answered(sent: EditItem[], outcome: SaveOutcome): void {
    if (this.account !== signedIn) return
    if (outcome.kind === 'refused') {
      this.putBack(outcome.message)
      return
    }
    this.out = false
    const answer = outcome.arrangement
    if (outcome.kind === 'saved')
      for (const [key, id] of adoptIds(sent, answer)) this.ids.set(key, id)
    this.revision = answer.revision
    this.stored = keyed(answer, withIds(this.latest, this.ids))
    writeRead(LIBRARY_ARRANGEMENT, answer)
    void invalidate(LIBRARY_STATUS, ...groupViewReads())
    const next = this.waiting
    this.waiting = undefined
    if (outcome.kind === 'conflict' || next === undefined) {
      this.latest = this.stored
      this.draw(
        this.stored,
        outcome.kind === 'conflict' ? 'changed-elsewhere' : 'saved',
      )
      return
    }
    const shown = withIds(next, this.ids)
    this.latest = shown
    this.draw(shown, 'saving')
    this.send(shown)
  }

  /**
   * No answer, or none that says: the save may be stored all the same, so
   * what is stored is read again and drawn. It is taken from the store and
   * not left to `initial`, which does not change where that arrangement was
   * read already, while the save was out.
   */
  private failed(sent: EditItem[]): void {
    if (this.account !== signedIn) return
    this.lost = this.waiting === undefined ? sent : undefined
    this.putBack(undefined)
    void invalidate(
      LIBRARY_ARRANGEMENT,
      LIBRARY_STATUS,
      ...groupViewReads(),
    ).then(() => {
      const read = entryOf(LIBRARY_ARRANGEMENT)?.answer
      if (read !== undefined) this.read(read)
    })
  }

  /** The last stored arrangement drawn again, and what was waiting dropped. */
  private putBack(message: string | undefined): void {
    this.out = false
    this.waiting = undefined
    this.latest = this.stored
    this.draw(this.stored, { notSaved: message })
  }
}

/**
 * The arrangement to draw, what the saves have come to, and `commit`,
 * which draws `next` at once and stores it, `from` being the items it was
 * made from. A 200 is stored as the arrangement read, reads the sidebar's
 * status again and marks the groups' pages stale. A 409 does the same with
 * its own, and draws it. A refusal or a failure draws the last stored one,
 * and a failure reads it again. All but a 200 drop what was waiting. One
 * read later than `initial` is drawn while no save is out, unless older.
 */
export function useArrangementSaves(initial: Arrangement): {
  items: EditItem[]
  status: SaveStatus
  commit(next: EditItem[], from: readonly EditItem[]): void
} {
  const [drawn, setDrawn] = useState<{ items: EditItem[]; status: SaveStatus }>(
    () => ({ items: keyed(initial, []), status: 'idle' }),
  )
  const [saves] = useState(
    () =>
      new Saves(initial, (items, status) =>
        setDrawn((was) => ({ items, status: status ?? was.status })),
      ),
  )
  useEffect(() => saves.read(initial), [saves, initial])
  const commit = useCallback(
    (next: EditItem[], from: readonly EditItem[]) => saves.commit(next, from),
    [saves],
  )
  return { items: drawn.items, status: drawn.status, commit }
}
