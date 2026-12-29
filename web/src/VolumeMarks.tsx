/**
 * **Mark as read** and **Mark as unread** for one volume, at the top of its
 * panel: the request Select sends, with one cover's key. Only what applies is
 * drawn.
 */
import {
  type KeyboardEvent,
  useCallback,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import { OPENING_SAVE_WAIT_MS, progressSavedWithin } from './api'
import type { MarkAction } from './coverSelection'
import { HeldButton } from './HeldButton'
import { markCovers, type Narrow, type WorkCard } from './library'
import { sentenceOf } from './message'
import { invalidateLibraryViews } from './pageReads'

export function VolumeMarks({
  work: w,
  narrow,
}: {
  work: WorkCard
  narrow?: Narrow
}) {
  const [pending, setPending] = useState(false)
  const [failure, setFailure] = useState<string>()
  // Set as the press is taken, where `pending` is drawn only later: a second
  // press before that draw sends nothing either.
  const out = useRef(false)
  const section = useRef<HTMLElement>(null)
  /** A button taken out of the page while it had the focus. */
  const lost = useRef<HTMLButtonElement>(null)
  // One function for the life of the component: a new one would have React
  // detach and attach the ref at every draw. A ref is detached while its
  // button is still in the page, so the focus can still be asked for.
  const watch = useCallback((button: HTMLButtonElement) => {
    return () => {
      if (document.activeElement === button) lost.current = button
    }
  }, [])
  useLayoutEffect(() => {
    const gone = lost.current
    lost.current = null
    // A ref is also detached from a button that stays, as a hidden page's is.
    if (gone !== null && !gone.isConnected) {
      section.current?.querySelector('button')?.focus()
    }
  })

  const mark = async (action: MarkAction) => {
    if (out.current) return
    out.current = true
    setPending(true)
    setFailure(undefined)
    try {
      await progressSavedWithin(OPENING_SAVE_WAIT_MS)
      await markCovers(action, new Set([`book:${w.id}` as const]), narrow)
      // The mark is committed even if a read after it fails.
      await invalidateLibraryViews().catch(() => undefined)
    } catch (err: unknown) {
      setFailure(sentenceOf(err))
    } finally {
      out.current = false
      setPending(false)
    }
  }

  const button = (action: MarkAction) => ({
    ref: watch,
    type: 'button' as const,
    held: pending,
    onClick: () => void mark(action),
    // A key held down goes on pressing what has focus, and once the mark lands
    // that is the button that undoes it.
    onKeyDown: (event: KeyboardEvent) => {
      if (event.repeat && event.key === 'Enter') event.preventDefault()
    },
  })

  return (
    <section ref={section} className="volume-marks" aria-label="Read state">
      <div className="mark-actions">
        {!w.finished && (
          <HeldButton key="read" {...button('read')}>
            Mark as read
          </HeldButton>
        )}
        {!w.unread && (
          <HeldButton key="unread" {...button('unread')}>
            Mark as unread
          </HeldButton>
        )}
      </div>
      {failure !== undefined && (
        <p className="mark-failure" role="alert">
          {failure}
        </p>
      )}
    </section>
  )
}
