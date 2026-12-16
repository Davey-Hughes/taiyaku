/**
 * The book reader's dictionary: a selected word looked up in this server's
 * dictionary for the book's language, each sense set out, and the meaning
 * kept on the word as a note to learn it by.
 */
import { useRef } from 'react'
import type { DictionaryEntry } from './api'
import type { CharacterCard } from './book'
import { BookCharacters } from './BookCharacters'
import { Switch } from './BookSettings.tsx'
import { usePanelFocus } from './focus'

/** Where a lookup stands. */
export type Looked =
  | { kind: 'looking' }
  | { kind: 'none'; lang: string }
  | { kind: 'found'; entries: DictionaryEntry[] }
  | { kind: 'failed'; why: string }

/** A word's entries, each to be kept on the word with "Save word". */
export function LookupPanel({
  word,
  looked,
  cards = [],
  tapsPass = false,
  earlier,
  onEarlier,
  onSave,
  onClose,
}: {
  word: string
  looked: Looked
  /** The characters the word names, drawn above what the dictionary says. */
  cards?: CharacterCard[]
  /**
   * Whether a word's characters are asked for from the books before this one
   * too; the switch is drawn only with `onEarlier`, where an edition's
   * characters are asked for at all.
   */
  earlier?: boolean
  onEarlier?: (on: boolean) => void
  /** Whether a tap goes through the panel to the text under it. */
  tapsPass?: boolean
  /**
   * Keep `entry` on the word; none until the notes have been read, which a
   * word saved before would be written over by.
   */
  onSave?: (entry: DictionaryEntry) => void
  onClose: () => void
}) {
  const panelRef = useRef<HTMLDivElement>(null)
  usePanelFocus(panelRef, true)
  return (
    <div
      className="docked-panel book-lookup-panel"
      role="dialog"
      aria-label="Look up"
      ref={panelRef}
      tabIndex={-1}
      style={tapsPass ? { pointerEvents: 'none' } : undefined}
    >
      <div className="reader-panel-head">
        <strong className="reader-panel-title">{word}</strong>
        <button type="button" className="reader-button" onClick={onClose}>
          Close
        </button>
      </div>
      <BookCharacters cards={cards} />
      {looked.kind === 'looking' && <p>Looking it up…</p>}
      {looked.kind === 'none' && (
        <p>This server has no dictionary for {looked.lang}.</p>
      )}
      {looked.kind === 'failed' && <p>{looked.why}</p>}
      {looked.kind === 'found' && looked.entries.length === 0 && (
        <p>Not in the dictionary.</p>
      )}
      {looked.kind === 'found' &&
        looked.entries.map((entry, i) => (
          <section key={i} className="book-lookup-entry">
            <p>
              <strong>{entry.word}</strong> {entry.pos && <em>{entry.pos}</em>}
              {entry.via && entry.via !== entry.word && (
                <> · from {entry.via}</>
              )}
            </p>
            <ol>
              {entry.glosses.map((gloss, j) => (
                <li key={j}>{gloss}</li>
              ))}
            </ol>
            <button
              type="button"
              className="reader-button"
              disabled={!onSave}
              onClick={() => onSave?.(entry)}
            >
              Save word
            </button>
          </section>
        ))}
      {onEarlier && (
        <Switch
          label="Include earlier books"
          checked={earlier !== false}
          onChange={onEarlier}
        />
      )}
    </div>
  )
}
