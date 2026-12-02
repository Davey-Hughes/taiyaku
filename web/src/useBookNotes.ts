import { useEffect, useMemo, useRef, useState } from 'react'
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
import { mergeSince, type Note, type NotesDoc, sameNotes } from './notes'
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
   * Replace the notes, a step the history can undo. `next` is read as built
   * from `notes` here, and laid over a merge that came after it was drawn.
   */
  change: (next: Note[]) => void
  undo: () => void
  redo: () => void
  /** What the last write said, where it did not simply land. */
  notice?: string
}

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
  // What a write reads: the notes, with their history, and the document and
  // validator they are sent against, each set as a read, a change or an
  // answer comes rather than as the hook draws, so that neither runs ahead of
  // the other (O658). `history` is what is drawn, set alongside.
  const book = useRef<{
    doc?: NotesDoc
    etag?: string
    history: History<Note[]>
  }>({ history })

  useEffect(() => {
    let live = true
    getNotes(work)
      .then(({ doc, etag }) => {
        if (!live) return
        book.current = { doc, etag, history: emptyHistory(doc.notes) }
        setHistory(book.current.history)
        setReady(true)
      })
      .catch((why: unknown) => {
        if (live) setNotice(`These notes could not be read: ${String(why)}`)
      })
    return () => {
      live = false
    }
  }, [work])

  const save = useMemo(
    () =>
      debounce(async () => {
        const { doc, etag, history: from } = book.current
        const gate = writeGate(doc, etag)
        if (gate.kind === 'wait') return
        if (gate.kind === 'refuse') {
          setNotice(gate.notice)
          return
        }
        const sent = current(from)
        const outcome = await saveNotes(work, gate.etag, gate.doc, sent, {
          put: putNotes,
          get: getNotes,
        })
        if (outcome.kind === 'refused') {
          setNotice(outcome.notice)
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
          const mine = current(book.current.history)
          book.current = {
            doc: outcome.doc,
            etag: outcome.etag,
            history: sameNotes(mine, sent)
              ? emptyHistory(merged)
              : record(
                  emptyHistory(merged),
                  mergeSince(merged, sent, mine),
                  sameNotes,
                ),
          }
          setHistory(book.current.history)
          // No write is started here: the change made while the write was
          // out came through `change`, `undo` or `redo`, whose own write
          // sends it (the rebuilt notes, or, where it fired before this
          // answer, the change itself, as a second write). One started here
          // would be a write no change asked for, and would also fire after
          // an unmount.
          setNotice(outcome.notice)
        } else {
          book.current = {
            ...book.current,
            doc: outcome.doc,
            etag: outcome.etag,
          }
          setNotice(undefined)
        }
      }, SAVE_AFTER_MS),
    [work],
  )
  useEffect(() => () => save.flush(), [save])

  return useMemo(() => {
    const drawn = current(history)
    const step = (to: (h: History<Note[]>) => History<Note[]>) => {
      book.current.history = to(book.current.history)
      setHistory(book.current.history)
      save()
    }
    return {
      notes: drawn,
      ready,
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
      notice,
    }
  }, [history, ready, notice, save])
}
