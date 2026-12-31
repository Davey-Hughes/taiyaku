import { useEffect, useMemo, useState } from 'react'
import { getNotes, putNotes } from './api'
import { debounce } from './debounce'
import {
  current,
  emptyHistory,
  type History,
  record,
  redo,
  undo,
} from './history'
import { KeptNotes, NOT_LAID, OVERRULED } from './keptNotes'
import { mergeSince, type Note, type NotesDoc, sameNotes } from './notes'
import { inTurn, readInTurn, send, signInNow } from './notesTurns'
import { saveNotes, writeGate } from './notesWrite'

/**
 * How long after the last change the notes are written. `App.tsx`'s
 * `NOTES_DEBOUNCE_MS`, picked for the same reason: a note is prose, and a
 * reader pausing mid-sentence should not spend a round trip on it.
 */
const SAVE_AFTER_MS = 700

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
  /** What it keeps in this browser of what is not saved. */
  kept: KeptNotes
  /** Words in a note's box that are not yet the note's, and when they were typed. */
  typed?: { id: string; body: string; updated: string }
}

const opened = (work: string, account: number | undefined): Session => ({
  history: emptyHistory([]),
  shown: true,
  queued: false,
  merges: 0,
  signedIn: signInNow(),
  kept: new KeptNotes(work, account),
})

/**
 * Keep in this browser what `session` holds over the notes last stored, the
 * words in a note's box among them.
 */
function keep(session: Session): void {
  if (!session.doc) return
  const { typed } = session
  const notes = current(session.history).map((note) =>
    note.id === typed?.id ? { ...note, ...typed } : note,
  )
  session.kept.keep(session.doc.notes, notes)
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
      const [unanswered, recent] = session.kept.unanswered()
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
              session.kept.sending(sent, etag)
              keep(session)
              return putNotes(at, etag, doc, signal)
            }),
          get: (at) =>
            send(session.signedIn, 'reading notes', (signal) =>
              getNotes(at, signal),
            ),
        },
        unanswered,
        recent,
      ).catch(
        (why: unknown) => ({ kind: 'refused', notice: String(why) }) as const,
      )
      if (outcome.kind === 'refused') {
        tell(outcome.notice)
        return
      }
      session.kept.sent = []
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
              // The notes as read, or sent before, count as known: a note
              // deleted by `sent` and put back since as it was is no change
              // over another device's.
              mergeSince(merged, sent, mine, [gate.doc.notes, ...unanswered]),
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
      void inTurn(work, () => write(merges))
    }, SAVE_AFTER_MS)
  }, [work, session])

  useEffect(() => {
    session.shown = true
    let live = true
    const letGo = session.kept.hold()
    readInTurn(work, async () => {
      const asking = session.kept.ask()
      const read = await send(session.signedIn, 'reading notes', (signal) =>
        getNotes(work, signal),
      )
      return { ...read, asked: await asking }
    })
      .then(({ doc, etag, asked }) => {
        if (!live) return
        session.doc = doc
        session.etag = etag
        const laid = session.kept.lay(doc.notes, etag, asked)
        // Laid as a step the reader can undo, and sent at once.
        session.history = record(emptyHistory(doc.notes), laid.notes, sameNotes)
        if (!sameNotes(laid.notes, doc.notes)) {
          save()
          save.flush()
        }
        if (laid.overruled) {
          // As a merge is told of: the write just queued does not take it down.
          session.merges += 1
          setNotice(OVERRULED)
        } else if (laid.waits) setNotice(NOT_LAID)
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
      letGo()
      // Closing the book, or moving to another work, makes a change still
      // in its 700 ms due now; it goes once the write out, if any, answers.
      save.flush()
    }
  }, [work, session, save])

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
