import { type ReactNode, useEffect } from 'react'
import { useLatest } from './hooks'

export type ConflictOfferCopy =
  | { kind: 'comic-page'; page: number; editionLabel?: string }
  | { kind: 'book-percent'; percent: number; editionLabel?: string }
  | { kind: 'other-edition'; editionLabel: string }
  | { kind: 'finished' }

export interface PositionConflictBannerProps {
  offer: ConflictOfferCopy
  chromeVisible: boolean
  onAccept: () => void
  onDismiss: () => void
  onDrawn?: () => void
}

function offerCopy(offer: ConflictOfferCopy): string {
  switch (offer.kind) {
    case 'comic-page': {
      const label = offer.editionLabel?.trim()
      return label
        ? `Continue from page ${offer.page} (${label})`
        : `Continue from page ${offer.page}`
    }
    case 'book-percent': {
      const label = offer.editionLabel?.trim()
      return label
        ? `Continue from ${offer.percent}% (${label})`
        : `Continue from ${offer.percent}%`
    }
    case 'other-edition': {
      const label = offer.editionLabel.trim()
      return label ? `Continue in ${label}` : 'Continue in another edition'
    }
    case 'finished':
      return 'Finished on another device. Go to the last page'
  }
}

/**
 * Dismissible status banner offered when a save learns another device holds a
 * newer place or finish on the server.
 */
export function PositionConflictBanner({
  offer,
  chromeVisible,
  onAccept,
  onDismiss,
  onDrawn,
}: PositionConflictBannerProps): ReactNode {
  const onDrawnRef = useLatest(onDrawn)
  useEffect(() => {
    onDrawnRef.current?.()
  }, [onDrawnRef])

  return (
    <div
      role="status"
      className="position-conflict-banner"
      data-chrome-visible={chromeVisible ? '' : undefined}
      data-ring="controls"
    >
      <button
        type="button"
        className="position-conflict-offer"
        onClick={onAccept}
      >
        {offerCopy(offer)}
      </button>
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
