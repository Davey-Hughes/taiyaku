import { type ReactNode, useLayoutEffect, useRef } from 'react'
import type { CoverKey, CoverList } from './coverSelection'
import { useReveals } from './pageSlot'
import type { CoverSelection } from './useCoverSelection'

/** Selection actions share the page head with its persistent Select toggle. */
export function SelectRow({
  selection,
  before,
  children,
  disabled,
  scope,
}: {
  selection: CoverSelection
  before?: ReactNode
  children?: ReactNode
  disabled?: boolean
  scope?: string
}) {
  const { active, entering, pending, keys, error } = selection
  const entry = useRef<HTMLButtonElement>(null)
  const reveals = useReveals()
  const beforeCommit = useRef({ active: false, scope, reveals })
  useLayoutEffect(() => {
    const previous = beforeCommit.current
    const focus = document.activeElement
    if (active && !focus?.matches('.cover-toggle')) {
      entry.current?.focus({ preventScroll: true })
    } else if (
      !active &&
      previous.active &&
      previous.scope === scope &&
      previous.reveals === reveals &&
      (focus === document.body || focus?.matches('.cover-dot'))
    ) {
      entry.current?.focus({ preventScroll: true })
    }
    beforeCommit.current = { active, scope, reveals }
  }, [active, scope, reveals])

  const held = pending || keys.size === 0
  const pressed = active || entering
  return (
    <div
      className={active ? 'select-tools select-row' : 'select-tools'}
      role="group"
      aria-label={active ? 'Cover selection' : undefined}
    >
      {!active && before}
      <button
        ref={entry}
        type="button"
        className="select-entry"
        disabled={!pressed && disabled}
        aria-pressed={pressed}
        onClick={pressed ? selection.cancel : selection.start}
      >
        Select
      </button>
      {children && (
        <div className="select-view" inert={active}>
          {children}
        </div>
      )}
      {active && (
        <>
          <div className="select-count-slot">
            <span className="select-count" role="status">
              {keys.size} selected
            </span>
          </div>
          <button
            type="button"
            className="select-read"
            disabled={held}
            onClick={() => void selection.submit('read')}
          >
            Mark as read
          </button>
          <button
            type="button"
            className="select-unread"
            disabled={held}
            onClick={() => void selection.submit('unread')}
          >
            Mark as unread
          </button>
          {error !== undefined && (
            <p className="select-error" role="alert">
              {error}
            </p>
          )}
        </>
      )}
    </div>
  )
}

/** The idle dot and the full-tile selection target share their corner mark. */
export function CoverToggle({
  selection,
  list,
  order,
  cover,
  title,
}: {
  selection: CoverSelection
  list: CoverList
  order: readonly CoverKey[]
  cover: CoverKey
  title: string
}) {
  const { active, entering, keys, pending } = selection
  const pressed = active && keys.has(cover)
  return (
    <button
      type="button"
      className={active ? 'cover-toggle' : 'cover-dot'}
      tabIndex={active ? undefined : -1}
      aria-label={active ? title : `Select ${title}`}
      aria-pressed={active ? pressed : undefined}
      aria-disabled={pending || entering || undefined}
      onClick={(event) => selection.toggle(list, order, cover, event.shiftKey)}
    >
      <span className="cover-indicator" aria-hidden="true">
        {pressed && (
          <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
            <path
              d="m3 8 3 3 7-7"
              fill="none"
              stroke="currentColor"
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
            />
          </svg>
        )}
      </span>
    </button>
  )
}
