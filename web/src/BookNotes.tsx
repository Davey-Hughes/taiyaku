/**
 * The book reader's notes: the panel a note is written in, the list of every
 * note (`a`), and the bar a selection offers its highlights from.
 */
import {
  type RefObject,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import { type Book, editionOrder } from './book'
import { excerpt } from './bookNotes'
import { usePanelFocus } from './focus'
import type { Note } from './notes'
import { DEFAULT_COLOUR } from './palette'
import { ColourDot, Swatches } from './Swatches'

/**
 * One note, its words written as they are typed and kept on leaving the box,
 * so a step of the undo history is a thought rather than a letter.
 */
export function NoteEditor({
  book,
  note,
  onTyped,
  onChange,
  onDelete,
  onClose,
}: {
  book: Book
  note: Note
  /** The words in the box and when they were typed, before they are the note's. */
  onTyped?: (body: string, at: string) => void
  onChange: (next: Note) => void
  onDelete: () => void
  onClose: () => void
}) {
  const panelRef = useRef<HTMLDivElement>(null)
  usePanelFocus(panelRef, true)
  const [draft, setDraft] = useState(note.body)
  // The note's words as the box last met them. Changed from outside, as by an
  // undo, they are taken up unless the box holds words not yet written.
  const [had, setHad] = useState(note.body)
  if (note.body !== had) {
    setHad(note.body)
    if (draft === had) setDraft(note.body)
  }
  const typedAt = useRef('')
  const kept = useRef({ note, draft, typedAt, onChange })
  kept.current = { note, draft, typedAt, onChange }
  // As the panel goes, and as the note changes under words not yet written: a
  // colour can be pressed without the box being left, and the page then left.
  useEffect(() => {
    void note.updated
    return () => keepDraft(kept)
  }, [note.updated])
  const marked = excerpt(book, note)
  return (
    <div
      className="docked-panel"
      role="dialog"
      aria-label="Note"
      ref={panelRef}
      tabIndex={-1}
    >
      <div className="reader-panel-head">
        <strong className="reader-panel-title">Note</strong>
        <button type="button" className="reader-button" onClick={onClose}>
          Close
        </button>
      </div>
      {marked && <blockquote className="book-note-quote">{marked}</blockquote>}
      <textarea
        className="reader-field"
        aria-label="Note"
        rows={4}
        value={draft}
        onChange={(event) => {
          typedAt.current = new Date().toISOString()
          setDraft(event.target.value)
          onTyped?.(event.target.value, typedAt.current)
        }}
        onBlur={() => keepDraft(kept)}
      />
      <Swatches
        chosen={note.color ?? DEFAULT_COLOUR}
        onPick={(color) =>
          onChange({ ...note, color, updated: new Date().toISOString() })
        }
      />
      <button
        type="button"
        className="reader-button"
        onClick={() => {
          // Written as the panel goes, the box's words would bring the note back.
          kept.current.draft = kept.current.note.body
          onDelete()
        }}
      >
        Delete
      </button>
    </div>
  )
}

/**
 * The words typed into a note's box, written to it where they differ. The
 * written note is kept as the one in hand: a panel closed before it is drawn
 * with that note would otherwise write the same words again as it goes, a
 * second undo step.
 *
 * Dated by when they were typed: Firefox leaves the box as its tab is closed,
 * and words dated then would go over what another device wrote since. A change
 * to the note after the typing, a colour, is not dated back.
 */
function keepDraft(
  kept: RefObject<{
    note: Note
    draft: string
    typedAt: RefObject<string>
    onChange: (next: Note) => void
  }>,
) {
  const { note, draft, typedAt, onChange } = kept.current
  if (draft === note.body) return
  const at = typedAt.current
  const updated =
    Date.parse(at) > Date.parse(note.updated) ? at : new Date().toISOString()
  const next = { ...note, body: draft, updated }
  kept.current.note = next
  onChange(next)
}

/**
 * Every note on the work, in the order the book runs, each a way to it. A note
 * can be on an edition the book lacks, a comic or one taken out: it comes
 * last, disabled, having no block to go to here, as `NotePanel` lists a note
 * it cannot reach.
 */
export function NoteList({
  book,
  notes,
  ready,
  failed,
  onOpen,
  onClose,
  onExport,
}: {
  book: Book
  notes: Note[]
  /** Whether the notes have been read: until then an empty list is not yet "none". */
  ready: boolean
  /** Whether reading them failed; the reader's notice bar says why. */
  failed: boolean
  onOpen: (note: Note) => void
  onClose: () => void
  /** Hand the viewer every highlight as cards for Anki. */
  onExport: () => void
}) {
  const panelRef = useRef<HTMLDivElement>(null)
  usePanelFocus(panelRef, true)
  const held = (edition: string) => Object.hasOwn(book.editions, edition)
  const lacked = notes.map((note) => note.edition).filter((key) => !held(key))
  const order = [...editionOrder(book), ...lacked.sort()]
  const sorted = notes.toSorted(
    (a, b) =>
      order.indexOf(a.edition) - order.indexOf(b.edition) ||
      a.slot - b.slot ||
      (a.text?.start ?? 0) - (b.text?.start ?? 0),
  )
  return (
    <div
      className="docked-panel"
      role="dialog"
      aria-label="Notes"
      ref={panelRef}
      tabIndex={-1}
    >
      <div className="reader-panel-head">
        <strong className="reader-panel-title">Notes</strong>
        <button type="button" className="reader-button" onClick={onExport}>
          Export words
        </button>
        <button type="button" className="reader-button" onClick={onClose}>
          Close
        </button>
      </div>
      {sorted.length === 0 ? (
        <p>
          {failed
            ? 'These notes could not be read. Reload the page to try again.'
            : ready
              ? 'No notes yet. Select some words to highlight them, or press n for a note on the paragraph at the top.'
              : 'Loading notes…'}
        </p>
      ) : (
        <ol className="book-contents">
          {sorted.map((note) => (
            <li key={note.id}>
              {held(note.edition) ? (
                <button type="button" onClick={() => onOpen(note)}>
                  <span className="book-note-quote">{excerpt(book, note)}</span>
                  {note.body && <span>{note.body}</span>}
                </button>
              ) : (
                <button type="button" disabled>
                  <span className="reader-meta">
                    <ColourDot colour={note.color} />
                    {note.edition} slot {note.slot + 1} · not in this book
                  </span>
                  <span>{note.body || <em>empty</em>}</span>
                </button>
              )}
            </li>
          ))}
        </ol>
      )}
    </div>
  )
}

/** How far the bar keeps from the selection and from the window's edges. */
const BAR_GAP = 8

/**
 * The highlights a selection can become, and a note on it, beside the
 * selection: under it, or vertical, left of it, a line there being the
 * column's whole height. On the other side where it would leave the window,
 * and held inside the window either way.
 */
export function SelectionBar({
  near,
  vertical,
  onHighlight,
  onNote,
  onLookUp,
}: {
  near: { left: number; top: number; right: number; bottom: number }
  vertical: boolean
  onHighlight: (colour: string) => void
  onNote: () => void
  onLookUp: () => void
}) {
  const bar = useRef<HTMLDivElement>(null)
  const [at, setAt] = useState<{ left: number; top: number }>()
  useLayoutEffect(() => {
    const el = bar.current
    if (!el) return
    const { width, height } = el.getBoundingClientRect()
    const wide = window.innerWidth
    const high = window.innerHeight
    let left = near.left
    let top = near.bottom + BAR_GAP
    if (vertical) {
      left = near.left - BAR_GAP - width
      top = near.top
      if (left < BAR_GAP) left = near.right + BAR_GAP
    } else if (top + height > high - BAR_GAP) {
      top = near.top - BAR_GAP - height
    }
    const within = (v: number, room: number) =>
      Math.max(BAR_GAP, Math.min(v, room - BAR_GAP))
    setAt({ left: within(left, wide - width), top: within(top, high - height) })
  }, [near, vertical])
  return (
    <div
      ref={bar}
      className="book-selection-bar"
      role="toolbar"
      aria-label="Selection"
      // Measured before it is shown, so it is never drawn where it would not fit.
      style={at ?? { left: 0, top: 0, visibility: 'hidden' }}
    >
      <Swatches label="Colour to mark in" onPick={onHighlight} />
      <button type="button" className="reader-button" onClick={onNote}>
        Note
      </button>
      <button type="button" className="reader-button" onClick={onLookUp}>
        Look up
      </button>
    </div>
  )
}
