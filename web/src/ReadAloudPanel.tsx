import { useId, useRef } from 'react'
import { usePanelFocus } from './focus'
import { RATES, readAloudModule } from './modules/readAloud'

interface ReadAloudPanelProps {
  reading: boolean
  /** The speed kept, shown at the end of `RATES` it is read at when past one. */
  rate: number
  onPlay: () => void
  onStop: () => void
  onRate: (rate: number) => void
  onClose: () => void
}

/**
 * Reading aloud by pointer or finger, which `r` does by key: Play from the
 * sentence at the top, Stop, and the speed. Docked, so the text stays in view
 * while it is read, and closed without stopping the reading.
 */
export function ReadAloudPanel({
  reading,
  rate,
  onPlay,
  onStop,
  onRate,
  onClose,
}: ReadAloudPanelProps) {
  const panelRef = useRef<HTMLDivElement>(null)
  usePanelFocus(panelRef, true)
  const id = useId()
  const valid =
    typeof rate === 'number' && Number.isFinite(rate)
      ? rate
      : readAloudModule.defaults.rate
  const shown = Math.min(RATES[1], Math.max(RATES[0], valid))
  return (
    <div
      className="docked-panel"
      role="dialog"
      aria-label="Read aloud"
      ref={panelRef}
      tabIndex={-1}
    >
      <div className="reader-panel-head">
        <strong className="reader-panel-title">Read aloud</strong>
        <button type="button" className="reader-button" onClick={onClose}>
          Close
        </button>
      </div>
      <button
        type="button"
        className="reader-button read-aloud-play"
        onClick={reading ? onStop : onPlay}
      >
        {reading ? 'Stop' : 'Play'}
      </button>
      <div className="read-aloud-speed">
        <label htmlFor={id}>Speed</label>
        <input
          id={id}
          type="range"
          min={RATES[0]}
          max={RATES[1]}
          step={0.25}
          value={shown}
          aria-valuetext={`${shown} times`}
          onChange={(e) => onRate(Number(e.target.value))}
        />
        <output htmlFor={id} aria-hidden="true">
          {`${shown}×`}
        </output>
      </div>
    </div>
  )
}
