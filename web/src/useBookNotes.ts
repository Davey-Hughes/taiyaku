import { useEffect, useMemo, useState } from 'react'
import { getNotes, OPENING_SAVE_WAIT_MS, putNotes } from './api'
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

/** `before`, or `OPENING_SAVE_WAIT_MS` after the call, whichever comes first. */
function within(before: Promise<unknown>): Promise<void> {
  let timer: ReturnType<typeof setTimeout> | undefined
  const late = new Promise<void>((resolve) => {
    timer = setTimeout(resolve, OPENING_SAVE_WAIT_MS)
  })
  return Promise.race([before, late]).then(() => clearTimeout(timer))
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
  return before ? within(before).then(read) : read()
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
}

const opened = (): Session => ({
  history: emptyHistory([]),
  shown: true,
  queued: false,
  merges: 0,
  signedIn,
})

/**
 * A work's notes for the book reader: read once, changed as a whole document
 * kept in an undo history, and written a moment after the last change, kept
 * on top of another device's where the two met.
 */
export function useBookNotes(work: string): BookNotes {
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
  const [held, setHeld] = useState(() => ({ work, session: opened() }))
  let session = held.session
  if (held.work !== work) {
    session = opened()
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
      const outcome = await saveNotes(work, gate.etag, gate.doc, sent, {
        put: (at, etag, doc) =>
          send(session.signedIn, 'writing notes', (signal) =>
            putNotes(at, etag, doc, signal),
          ),
        get: (at) =>
          send(session.signedIn, 'reading notes', (signal) =>
            getNotes(at, signal),
          ),
      }).catch(
        (why: unknown) => ({ kind: 'refused', notice: String(why) }) as const,
      )
      if (outcome.kind === 'refused') {
        tell(outcome.notice)
        return
      }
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
    readInTurn(work, () =>
      send(session.signedIn, 'reading notes', (signal) =>
        getNotes(work, signal),
      ),
    )
      .then(({ doc, etag }) => {
        if (!live) return
        session.doc = doc
        session.etag = etag
        session.history = emptyHistory(doc.notes)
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
      // Closing the book, or moving to another work, makes a change still
      // in its 700 ms due now; it goes once the write out, if any, answers.
      save.flush()
    }
  }, [work, session, save])

  return useMemo(() => {
    const drawn = current(history)
    const step = (to: (h: History<Note[]>) => History<Note[]>) => {
      session.history = to(session.history)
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
      notice,
    }
  }, [history, ready, failed, notice, save, session])
}
