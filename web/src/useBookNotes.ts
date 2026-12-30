import { useEffect, useMemo, useState } from 'react'
import { getNotes, me, OPENING_SAVE_WAIT_MS, putNotes } from './api'
import { debounce } from './debounce'
import {
  current,
  emptyHistory,
  type History,
  record,
  redo,
  undo,
} from './history'
import { mergeSince, type Note, type NotesDoc, sameNotes } from './notes'
import { saveNotes, writeGate } from './notesWrite'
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
  type Unsaved,
  unsavedBetween,
  unsavedKey,
} from './unsavedNotes'
import { within } from './within'

/**
 * How long after the last change the notes are written. `App.tsx`'s
 * `NOTES_DEBOUNCE_MS`, picked for the same reason: a note is prose, and a
 * reader pausing mid-sentence should not spend a round trip on it.
 */
const SAVE_AFTER_MS = 700

/**
 * How long a notes request may go unanswered before it is given up, so that
 * one the network holds open, as a half-open connection can, ends its write's
 * turn as a refusal rather than holding the work's later writes and its next
 * read behind it. Long enough not to cut a slow link's round trip short. A
 * write given up may still have landed: the next, sent against the tag from
 * before it, then meets it as another device's write, merged and told.
 */
export const NOTES_ANSWER_MS = 15_000

export interface BookNotes {
  notes: Note[]
  /** Whether the notes have been read, before which a change would be written over them. */
  ready: boolean
  /**
   * Whether reading them failed. Told apart from `ready`, which stays false
   * then: nothing reads them again while the book is open, so a panel waiting
   * on `ready` alone would wait for good.
   */
  failed: boolean
  /**
   * Replace the notes, a step the history can undo. `next` is read as built
   * from `notes` here, and laid over a merge that came after it was drawn.
   */
  change: (next: Note[]) => void
  undo: () => void
  redo: () => void
  /** Make an edited document due before the reader is replaced. */
  flush: () => void
  /**
   * What a note's open box holds, as it is typed `at`. Kept in this browser, not a
   * step of the history nor sent: `change` takes the words as the box is left.
   */
  typed: (id: string, body: string, at: string) => void
  /** What the last write said, where it did not simply land. */
  notice?: string
}

/**
 * Each work's notes writes, one after another (O657): a write sent while
 * another is out carries the validator that write is about to move past, and
 * meets it as another device's. Keyed by work at module level, so that a
 * book closed and opened again reads after the closed one's writes, or at
 * `OPENING_SAVE_WAIT_MS`; only the chain is kept, and dropped once it drains.
 */
const writing = new Map<string, Promise<void>>()

/**
 * Which sign-in this tab's notes writes belong to. Notes are per account, so a
 * write sent under the next account's session would meet that account's notes
 * as another device's, and lay these over them.
 */
let signedIn = 0

/**
 * Drop every notes write not yet sent, and every request one still out would
 * make next, as the account signs out (`Gate.tsx`'s `signOut`); a book
 * opened after it reads at once.
 */
export function forgetNotesWrites(): void {
  signedIn += 1
  writing.clear()
}

/**
 * A notes request for a session opened under sign-in `account`: refused
 * unsent once that account has signed out, and given up once
 * `NOTES_ANSWER_MS` has passed with no answer.
 */
async function send<T>(
  account: number,
  what: string,
  request: (signal: AbortSignal) => Promise<T>,
): Promise<T> {
  if (account !== signedIn) throw new Error(`${what}: signed out`)
  const giveUp = new AbortController()
  const timer = setTimeout(() => {
    giveUp.abort(new Error(`${what}: no answer in ${NOTES_ANSWER_MS / 1000} s`))
  }, NOTES_ANSWER_MS)
  try {
    return await request(giveUp.signal)
  } catch (why) {
    // A browser may reject with its own abort error rather than the reason.
    throw giveUp.signal.aborted ? giveUp.signal.reason : why
  } finally {
    clearTimeout(timer)
  }
}

/** Run `write` once every write already queued for `work` has answered. */
function inTurn(work: string, write: () => Promise<void>): void {
  // `write` tells the reader of its own failure; one it did not foresee still
  // ends its turn, or every later write for the work would wait on it.
  const turn = (writing.get(work) ?? Promise.resolve())
    .then(write)
    .catch((why: unknown) => console.error(why))
  writing.set(work, turn)
  void turn.then(() => {
    if (writing.get(work) === turn) writing.delete(work)
  })
}

/**
 * `read`, once the writes still queued for `work` have answered or at
 * `OPENING_SAVE_WAIT_MS`, as a reader opening waits for progress saves
 * (O427): a write held open must not keep a book opened again from its notes.
 */
function readInTurn<T>(work: string, read: () => Promise<T>): Promise<T> {
  const before = writing.get(work)
  return before ? within(before, OPENING_SAVE_WAIT_MS).then(read) : read()
}

/**
 * One work's notes as a mount holds them, set as a read, a change or an
 * answer comes rather than as the hook draws (O658). A write for a work the
 * mount has left goes on with that work's own session; `shown` says whether
 * its answers may still change what is drawn.
 */
interface Session {
  doc?: NotesDoc
  etag?: string
  history: History<Note[]>
  shown: boolean
  /** Whether a write is queued and has not yet started. */
  queued: boolean
  /** How many merged answers have told the reader so. */
  merges: number
  /** The sign-in it was opened under. */
  signedIn: number
  /** Where it keeps what is not saved; absent where the account is not known. */
  keepsAt?: string
  /** Whether something may be kept there. */
  kept: boolean
  /** Where earlier openings kept what this one laid back, until it is kept or saved here. */
  found: string[]
  /** Each write sent since one last answered: any of them may have landed. */
  sent: Sent[]
  /** Words in a note's box that are not yet the note's, and when they were typed. */
  typed?: { id: string; body: string; updated: string }
}

const opened = (work: string, account: number | undefined): Session => ({
  history: emptyHistory([]),
  shown: true,
  queued: false,
  merges: 0,
  signedIn,
  keepsAt:
    account === undefined
      ? undefined
      : unsavedKey(account, ulid(Date.now(), cryptoRandom), work),
  kept: false,
  found: [],
  sent: [],
})

/**
 * Where books closed in this page kept what a later opening has since laid
 * back. A closed book's last writes can still be waiting their turn, and what
 * it kept again then would bring back a note deleted since.
 */
const takenOver = new Set<string>()

/**
 * Keep in this browser what `session` holds over the notes last stored, the
 * words in a note's box among them, or clear what it kept where all is saved.
 * What it found kept by an earlier opening goes only once that is done, so a
 * page left before the write lands, or a storage with no room, still has it.
 */
function keep(session: Session): void {
  if (!session.doc || session.keepsAt === undefined) return
  if (takenOver.has(session.keepsAt)) return
  const { typed } = session
  const notes = current(session.history).map((note) =>
    note.id === typed?.id ? { ...note, ...typed } : note,
  )
  const unsaved = unsavedBetween(session.doc.notes, notes, session.sent)
  if (unsaved.length > 0 || session.kept) {
    session.kept = true
    if (!keepUnsaved(session.keepsAt, unsaved)) return
    session.kept = unsaved.length > 0
  }
  for (const key of session.found.splice(0)) keepUnsaved(key, [])
}

/** Take the words in `id`'s box, or none where they are the note's own. */
function takeTyped(
  session: Session,
  id: string,
  body: string,
  updated: string,
): void {
  const own = current(session.history).find((note) => note.id === id)
  session.typed =
    own === undefined || own.body === body ? undefined : { id, body, updated }
}

/**
 * Whether the browser is still signed in as `account`, however late the server
 * answers, or undefined where it does not say. A tab goes on showing one account after another tab has
 * signed in as the next, and then reads that one's notes.
 */
async function stillSignedIn(account: number): Promise<boolean | undefined> {
  const who = await me().catch(() => undefined)
  return who && who.user_id === account
}

/** Keep nothing more in this browser, and clear what `session` had kept. */
function keepNothing(session: Session): void {
  if (session.keepsAt !== undefined && session.kept) {
    keepUnsaved(session.keepsAt, [])
  }
  session.keepsAt = undefined
  session.kept = false
}

/** Where kept words stay as they are, since the server did not say whose notes these are. */
const NOT_LAID =
  'Changes you made here earlier are not saved yet. Open the book again to bring them back.'

/** Where another device's later words stood over ones typed here and not saved. */
const OVERRULED =
  'A note you changed here was changed later on another device; those words were kept.'

/**
 * A work's notes for the book reader: read once, changed as a whole document
 * kept in an undo history, and written a moment after the last change, kept
 * on top of another device's where the two met. What is not yet saved is kept in
 * this browser for `account`, and laid back at the next read here.
 */
export function useBookNotes(work: string, account?: number): BookNotes {
  const [history, setHistory] = useState<History<Note[]>>(() =>
    emptyHistory([]),
  )
  const [notice, setNotice] = useState<string>()
  const [ready, setReady] = useState(false)
  const [failed, setFailed] = useState(false)
  // A mount moved to another work draws nothing of the one before: not its
  // notes, which a change would otherwise be built from, nor its notice, nor
  // that it was read. Its session is a new one, held as state rather than
  // memoised, since a session dropped and rebuilt would lose its validator.
  const [held, setHeld] = useState(() => ({
    work,
    session: opened(work, account),
  }))
  let session = held.session
  if (held.work !== work) {
    session = opened(work, account)
    setHeld({ work, session })
    setHistory(emptyHistory([]))
    setReady(false)
    setFailed(false)
    setNotice(undefined)
  }

  const save = useMemo(() => {
    const draw = () => {
      if (session.shown) setHistory(session.history)
    }
    const tell = (said: string | undefined) => {
      if (session.shown) setNotice(said)
    }
    // One write: the notes, document and validator as they stand when its
    // turn comes, so it is sent against what the write before it landed
    // with, and carries every change made while that one was out.
    const write = async (merges: number) => {
      session.queued = false
      const { doc, etag, history: from } = session
      const gate = writeGate(doc, etag)
      if (gate.kind === 'wait') return
      if (gate.kind === 'refuse') {
        tell(gate.notice)
        return
      }
      const sent = current(from)
      const before = session.sent.filter(
        (write) => write.before && Date.now() - write.at < LANDS_WITHIN_MS,
      )
      const outcome = await saveNotes(
        work,
        gate.etag,
        gate.doc,
        sent,
        {
          put: (at, etag, doc) =>
            send(session.signedIn, 'writing notes', (signal) => {
              // Kept with the write before it goes: the page may be left while
              // it is out. These notes, and not a merge's: another device's
              // note is no change made here.
              const write = { notes: sent, tag: etag, at: Date.now() }
              session.sent = [...session.sent, write]
              keep(session)
              return putNotes(at, etag, doc, signal)
            }),
          get: (at) =>
            send(session.signedIn, 'reading notes', (signal) =>
              getNotes(at, signal),
            ),
        },
        before.map(({ notes }) => notes),
      ).catch(
        (why: unknown) => ({ kind: 'refused', notice: String(why) }) as const,
      )
      if (outcome.kind === 'refused') {
        tell(outcome.notice)
        return
      }
      session.sent = []
      if (outcome.kind === 'merged') {
        // The history starts again at the merge: an undo past it would
        // write the other device's notes away. A change made while the
        // write was out was a step over the notes from before the merge, so
        // it is laid back over the merge, as one step after it, rather than
        // replaced by it (O293); `mergeSince` says why it is not simply
        // written again.
        const merged = outcome.doc.notes
        const mine = current(session.history)
        session.doc = outcome.doc
        session.etag = outcome.etag
        session.history = sameNotes(mine, sent)
          ? emptyHistory(merged)
          : record(
              emptyHistory(merged),
              mergeSince(merged, sent, mine),
              sameNotes,
            )
        draw()
        // No write is queued here: the change made while the write was out
        // came through `change`, `undo` or `redo`, whose own write, queued
        // behind this one, sends the rebuilt notes against this answer's
        // validator. One queued here would be a write no change asked for,
        // and would also go after the book was closed.
        session.merges += 1
        tell(outcome.notice)
      } else {
        session.doc = outcome.doc
        session.etag = outcome.etag
        // A write queued before a merge was told of leaves that notice up:
        // it would take it down a round trip after it went up.
        if (session.merges === merges) tell(undefined)
      }
      keep(session)
    }
    // The 700 ms run out, or the book closed: the notes are due. A write
    // already queued and not yet started will read them when it goes, so a
    // burst of changes made while one write is out goes as one write.
    return debounce(() => {
      if (session.queued) return
      session.queued = true
      const merges = session.merges
      inTurn(work, () => write(merges))
    }, SAVE_AFTER_MS)
  }, [work, session])

  useEffect(() => {
    session.shown = true
    let live = true
    const letGo = session.keepsAt ? holdUnsaved(session.keepsAt) : undefined
    // Laid as a step the reader can undo, and sent at once.
    const layBack = (read: Note[], found: [string, Unsaved[]][]) => {
      const laid = layUnsaved(
        read,
        found.flatMap(([, unsaved]) => unsaved),
      )
      session.history = record(session.history, laid.notes, sameNotes)
      session.sent = stillOut(
        read,
        session.etag,
        found.flatMap(([, unsaved]) => unsaved),
      )
      session.found = found
        .map(([key]) => key)
        .filter((key) => key !== session.keepsAt)
      for (const key of session.found) takenOver.add(key)
      keep(session)
      if (!sameNotes(laid.notes, read)) {
        save()
        save.flush()
      }
      if (laid.overruled) {
        // As a merge is told of: the write just queued does not take it down.
        session.merges += 1
        setNotice(OVERRULED)
      }
    }
    readInTurn(work, async () => {
      const same = account === undefined ? undefined : stillSignedIn(account)
      // The notes read are then another account's, and none of them may be
      // kept as this one's.
      void same?.then((is) => {
        if (is === false) keepNothing(session)
      })
      const holding =
        account !== undefined && keptUnsaved(account, work).size > 0
          ? Promise.all([
              same && within(same, OPENING_SAVE_WAIT_MS),
              heldUnsaved(),
            ])
          : undefined
      const read = await send(session.signedIn, 'reading notes', (signal) =>
        getNotes(work, signal),
      )
      const [mine, held] = (await holding) ?? []
      return { ...read, mine, held }
    })
      .then(({ doc, etag, mine, held }) => {
        if (!live) return
        session.doc = doc
        session.etag = etag
        session.history = emptyHistory(doc.notes)
        if (account !== undefined && held && mine !== false) {
          const found = [...keptUnsaved(account, work)].filter(
            ([key]) => key === session.keepsAt || !held.has(key),
          )
          if (mine) layBack(doc.notes, found)
          else if (found.length > 0) setNotice(NOT_LAID)
        }
        setHistory(session.history)
        setReady(true)
      })
      .catch((why: unknown) => {
        if (!live) return
        setFailed(true)
        setNotice(`These notes could not be read: ${String(why)}`)
      })
    return () => {
      live = false
      session.shown = false
      letGo?.()
      // Closing the book, or moving to another work, makes a change still
      // in its 700 ms due now; it goes once the write out, if any, answers.
      save.flush()
    }
  }, [work, account, session, save])

  return useMemo(() => {
    const drawn = current(history)
    const step = (to: (h: History<Note[]>) => History<Note[]>) => {
      session.history = to(session.history)
      const { typed } = session
      if (typed) {
        const now = current(session.history).find((n) => n.id === typed.id)
        if (!now || now.body === typed.body) session.typed = undefined
      }
      keep(session)
      setHistory(session.history)
      save()
    }
    return {
      notes: drawn,
      ready,
      failed,
      // A change is built from the notes drawn. Where an answer has moved the
      // notes on since, it is laid over them as one made while the write was
      // out is, or it would write the other device's notes away (O658).
      change: (next: Note[]) =>
        step((h) => {
          const now = current(h)
          const laid = now === drawn ? next : mergeSince(now, drawn, next)
          return record(h, laid, Object.is)
        }),
      undo: () => step(undo),
      redo: () => step(redo),
      flush: save.flush,
      typed: (id: string, body: string, at: string) => {
        takeTyped(session, id, body, at)
        keep(session)
      },
      notice,
    }
  }, [history, ready, failed, notice, save, session])
}
