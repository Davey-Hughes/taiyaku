/**
 * A library's or a series' reading direction for this account, as a row of
 * its page's View panel: the row `FieldControl` draws for a browse
 * preference, over a choice the server holds.
 *
 * **It reads for itself.** The page never waits on the choices or fails with
 * them, and the document's seed leaves them out (`documentStart.ts`), so the
 * server and the browser's first render both draw the select disabled.
 *
 * **It keeps nothing of a choice itself.** A reader's `d` makes them too, and
 * a change of layout mounts the menu anew, so what is drawn of one, a failure
 * included, is `readingDirection.ts`'s to hold.
 */
import { useId, useSyncExternalStore } from 'react'
import type { Direction } from './modules/direction'
import { READING_DIRECTIONS } from './pageReads'
import {
  choiceFor,
  type DirectionSnapshot,
  type DirectionTarget,
  directionChanges,
  saveDirection,
  subscribeDirections,
} from './readingDirection'
import { usePage } from './usePage'

const CHOICES: readonly { direction: Direction | null; words: string }[] = [
  { direction: null, words: 'Automatic' },
  { direction: 'rtl', words: 'Right to left' },
  { direction: 'ltr', words: 'Left to right' },
]

export function DirectionField({ target }: { target: DirectionTarget }) {
  const {
    ready,
    answers: [snapshot],
    failures: [failure],
  } = usePage<[DirectionSnapshot]>([READING_DIRECTIONS])
  // Draws the field again at each change to what `choiceFor` goes by.
  useSyncExternalStore(subscribeDirections, directionChanges, () => 0)
  const noteId = useId()
  const choice =
    ready && snapshot !== undefined ? choiceFor(snapshot, target) : undefined
  const unread = choice === undefined && failure !== undefined
  return (
    <>
      <label>
        <span>Reading direction</span>
        <select
          value={choice?.direction ?? ''}
          disabled={choice === undefined}
          aria-describedby={unread ? noteId : undefined}
          onChange={(e) => {
            const { direction } = CHOICES[e.target.selectedIndex]
            void saveDirection(target, direction)
          }}
        >
          {CHOICES.map(({ direction, words }) => (
            <option key={words} value={direction ?? ''}>
              {words}
            </option>
          ))}
        </select>
      </label>
      {unread && (
        <p id={noteId} className="view-note">
          Reading direction could not be read.
        </p>
      )}
      {choice?.notSaved && (
        <p role="alert" className="view-note">
          Reading direction not saved.
        </p>
      )}
    </>
  )
}
