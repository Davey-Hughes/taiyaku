/**
 * What one opening of a work keeps in this browser of its unsaved notes, and
 * what it lays back of what earlier openings left. Both readers' (O1048,
 * O1074); `unsavedNotes.ts` has the rules and the storage.
 */
import { me, OPENING_SAVE_WAIT_MS } from './api'
import type { Note } from './notes'
import { cryptoRandom, ulid } from './ulid'
import {
  heldUnsaved,
  holdUnsaved,
  keepUnsaved,
  keptUnsaved,
  LANDS_WITHIN_MS,
  layUnsaved,
  type Sent,
  stillOut,
  unsavedBetween,
  unsavedKey,
} from './unsavedNotes'
import { within } from './within'

/** Where kept words stay as they are, since the server did not say whose notes these are. */
export const NOT_LAID =
  'Changes you made here earlier are not saved yet. Open the book again to bring them back.'

/** Where another device's later words stood over ones typed here and not saved. */
export const OVERRULED =
  'A note you changed here was changed later on another device; those words were kept.'

/** Where what was laid back was refused by the server, and stays kept. */
export const NOT_SAVED =
  'Changes you made here earlier could not be saved. They are still kept in this browser: '

/**
 * Where books closed in this page kept what a later opening has since laid
 * back. A closed book's last writes can still be waiting their turn, and what
 * it kept again then would bring back a note deleted since.
 */
const takenOver = new Set<string>()

/**
 * Whether the browser is still signed in as `account`, however late the server
 * answers, or undefined where it does not say. A tab goes on showing one account after another tab has
 * signed in as the next, and then reads that one's notes.
 */
async function stillSignedIn(account: number): Promise<boolean | undefined> {
  const who = await me().catch(() => undefined)
  return who && who.user_id === account
}

/**
 * How many writes with no answer are remembered. Each adds a copy of what it
 * changed to what is kept, and writes that go on failing would fill the
 * browser's storage.
 */
export const SENT_KEPT = 20

/** What is asked before anything kept is laid back. */
export interface Asked {
  /** Whether the account is still the one signed in; undefined where the server did not say. */
  mine: boolean | undefined
  /** The keys that open books answer for. */
  held: Set<string>
}

/** The notes as read, with what was kept laid over them. */
export interface Laid {
  notes: Note[]
  /** Whether another device's later words stood over ones from here. */
  overruled: boolean
  /** Whether something stays kept, since the server did not say whose notes these are. */
  waits: boolean
}

export class KeptNotes {
  /**
   * The writes sent since one last landed, any of which may have landed too:
   * the first of them and the last few (`SENT_KEPT`). With them, what was laid
   * back, which a reader closed in this page can still send.
   */
  sent: Sent[] = []
  private readonly work: string
  private readonly account: number | undefined
  /** Where it keeps what is not saved; absent where the account is not known. */
  private at: string | undefined
  /** Whether something may be kept there. */
  private kept = false
  /** Where earlier openings kept what this one laid back, until it is kept or saved here. */
  private found: string[] = []

  constructor(work: string, account: number | undefined) {
    this.work = work
    this.account = account
    if (account !== undefined) {
      this.at = unsavedKey(account, ulid(Date.now(), cryptoRandom), work)
    }
  }

  /** Answer the browser's other tabs for what is kept here, until called off. */
  hold(): () => void {
    return this.at === undefined ? () => undefined : holdUnsaved(this.at)
  }

  /**
   * Keep in this browser what `notes` hold over the ones last `stored`, or
   * clear what was kept where all is saved. What was found kept by an earlier
   * opening goes only once that is done, so a page left before the write
   * lands, or a storage with no room, still has it.
   */
  keep(stored: Note[], notes: Note[]): void {
    if (this.at === undefined || takenOver.has(this.at)) return
    const unsaved = unsavedBetween(stored, notes, this.sent)
    if (unsaved.length > 0 || this.kept) {
      this.kept = true
      if (!keepUnsaved(this.at, unsaved)) return
      this.kept = unsaved.length > 0
    }
    for (const key of this.found.splice(0)) keepUnsaved(key, [])
  }

  /**
   * Count `notes` as sent against `tag`, before the write goes. Past the
   * limit the first stays and the second goes: where the network was lost, the
   * first with no answer is the one most likely to have landed.
   */
  sending(notes: Note[], tag: string): void {
    this.sent.push({ notes, tag, at: Date.now() })
    if (this.sent.length > SENT_KEPT) this.sent.splice(1, 1)
  }

  /**
   * What `saveNotes` takes of the writes with no answer: all of them, and those
   * that may explain the notes with no other device in it. One of this opening's
   * may have landed at any time. One from before it had not as the notes were
   * read, and can only for so long after it went.
   */
  unanswered(): [Note[][], Note[][]] {
    const notesOf = (writes: Sent[]) => writes.map(({ notes }) => notes)
    const recent = this.sent.filter(
      ({ before, at }) => !before || Date.now() - at < LANDS_WITHIN_MS,
    )
    return [notesOf(this.sent), notesOf(recent)]
  }

  /**
   * Ask, as the notes are read, what laying back needs to know: undefined
   * where nothing is kept, and there is nothing to wait for.
   */
  ask(): Promise<Asked> | undefined {
    const { account, work } = this
    if (account === undefined) return undefined
    const same = stillSignedIn(account)
    // The notes read are then another account's, and none of them may be
    // kept as this one's.
    void same.then((is) => {
      if (is === false) this.keepNothing()
    })
    if (keptUnsaved(account, work).size === 0) return undefined
    return Promise.all([
      within(same, OPENING_SAVE_WAIT_MS),
      heldUnsaved(),
    ]).then(([mine, held]) => ({ mine: mine ?? undefined, held }))
  }

  /** Lay what earlier openings kept over the notes as `read` under `tag`. */
  lay(read: Note[], tag: string | undefined, asked: Asked | undefined): Laid {
    const asRead = { notes: read, overruled: false, waits: false }
    if (this.account === undefined || !asked || asked.mine === false) {
      return asRead
    }
    const found = [...keptUnsaved(this.account, this.work)].filter(
      ([key]) => key === this.at || !asked.held.has(key),
    )
    if (found.length === 0) return asRead
    if (!asked.mine) return { ...asRead, waits: true }
    const unsaved = found.flatMap(([, kept]) => kept)
    const laid = layUnsaved(read, unsaved)
    this.sent = stillOut(read, tag, unsaved)
    // A reader closed in this page can have its last write waiting its turn, and
    // that sends what is laid back here: it is no other device's when it lands.
    if (tag !== undefined && laid.notes !== read) {
      const at = Date.now()
      this.sent.push({ notes: laid.notes, tag, at, before: true })
    }
    this.found = found.map(([key]) => key).filter((key) => key !== this.at)
    for (const key of this.found) takenOver.add(key)
    this.keep(read, laid.notes)
    return { ...laid, waits: false }
  }

  /** Keep nothing more in this browser, and clear what was kept. */
  private keepNothing(): void {
    if (this.at !== undefined && this.kept) keepUnsaved(this.at, [])
    this.at = undefined
    this.kept = false
  }
}
