import type { ReactNode } from 'react'

export interface KeptNotesNoticeProps {
  said: string
  chromeVisible: boolean
  onDismiss: () => void
}

/**
 * What the comic reader says of notes this browser had kept unsaved, or of a
 * reading direction not saved. Drawn where `PositionConflictBanner` is, and in
 * its clothes; the reader shows one of them at a time.
 */
export function KeptNotesNotice({
  said,
  chromeVisible,
  onDismiss,
}: KeptNotesNoticeProps): ReactNode {
  return (
    <div
      role="status"
      className="position-conflict-banner"
      data-chrome-visible={chromeVisible ? '' : undefined}
      data-ring="controls"
    >
      <span>{said}</span>
      <button
        type="button"
        className="position-conflict-close"
        aria-label="Close"
        onClick={onDismiss}
      >
        <span aria-hidden="true">×</span>
      </button>
    </div>
  )
}
