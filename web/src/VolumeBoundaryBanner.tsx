import {
  type CSSProperties,
  type ReactNode,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import {
  bannerCenterPoint,
  bannerMessage,
  repeatActionLabel,
  type VolumeBoundaryAnchor,
  type VolumeBoundaryBannerState,
} from './volumeBoundary'

const CHROME_GAP = 10
const VIEWPORT_MARGIN = 20
const withChromeGap = (clearance: number | undefined) =>
  clearance === undefined ? undefined : clearance + CHROME_GAP

export interface VolumeBoundaryBannerProps {
  state: VolumeBoundaryBannerState
  anchor?: VolumeBoundaryAnchor
  chromeVisible: boolean
  topClearance?: number
  bottomClearance?: number
  animated?: boolean
  onConfirm: () => void
}

export function VolumeBoundaryBanner({
  state,
  anchor,
  chromeVisible,
  topClearance,
  bottomClearance,
  animated = true,
  onConfirm,
}: VolumeBoundaryBannerProps): ReactNode {
  const overlay = useRef<HTMLDivElement>(null)
  const pillAnchor = useRef<HTMLDivElement>(null)
  const [center, setCenter] = useState<{ x: number; y: number }>()
  const top = chromeVisible ? withChromeGap(topClearance) : undefined
  const bottom = chromeVisible ? withChromeGap(bottomClearance) : undefined

  // Visibility and copy can change what needs measuring without moving the anchor.
  // biome-ignore lint/correctness/useExhaustiveDependencies: State and chrome visibility trigger a measurement of the rendered DOM.
  useLayoutEffect(() => {
    const frame = overlay.current
    const pill = pillAnchor.current
    if (!frame || !pill) return

    const measure = () => {
      const frameRect = frame.getBoundingClientRect()
      const pillRect = pill.getBoundingClientRect()
      const style = getComputedStyle(frame)
      const topPadding = Number.parseFloat(style.paddingTop)
      const bottomPadding = Number.parseFloat(style.paddingBottom)
      const point = bannerCenterPoint({
        containerWidth: frameRect.width || window.innerWidth,
        containerHeight: frameRect.height || window.innerHeight,
        // Leave room for the browser to round the translated pill outwards.
        pillWidth: Math.ceil(pillRect.width),
        pillHeight: Math.ceil(pillRect.height),
        anchor,
        topSafeClearance: topPadding || (top ?? VIEWPORT_MARGIN),
        bottomSafeClearance: bottomPadding || (bottom ?? VIEWPORT_MARGIN),
      })
      setCenter((previous) =>
        previous?.x === point.x && previous.y === point.y ? previous : point,
      )
    }
    measure()
    const observer =
      typeof ResizeObserver === 'undefined'
        ? undefined
        : new ResizeObserver(measure)
    observer?.observe(frame)
    observer?.observe(pill)
    window.addEventListener('resize', measure)
    return () => {
      observer?.disconnect()
      window.removeEventListener('resize', measure)
    }
  }, [anchor, state, chromeVisible, top, bottom])

  const message = bannerMessage(state)
  const motion = animated ? '' : undefined
  let pill: ReactNode
  if (state.kind === 'armed-next' || state.kind === 'armed-previous') {
    const next = state.kind === 'armed-next'
    const current = `${next ? 'End' : 'Start'} of ${state.hint.currentShortLabel}`
    const kind = state.hint.targetIsIssue ? 'issue' : 'volume'
    const target = `${next ? 'Next' : 'Previous'} ${kind}: ${state.hint.targetTitle}`
    pill = (
      <button
        type="button"
        className="volume-boundary-pill volume-boundary-pill-armed"
        data-animated={motion}
        aria-label={`${current}. ${target}. Activate to open.`}
        onClick={onConfirm}
      >
        {!next && <span aria-hidden="true">‹</span>}
        <span
          style={{
            minWidth: 0,
            overflow: 'hidden',
            textOverflow: 'ellipsis',
            whiteSpace: 'nowrap',
          }}
        >
          {current}
        </span>
        <span className="volume-boundary-action" style={{ flexShrink: 0 }}>
          {` · ${repeatActionLabel(state.interaction)} for ${state.hint.targetShortLabel}`}
        </span>
        {next && <span aria-hidden="true">›</span>}
      </button>
    )
  } else if (state.kind !== 'hidden') {
    pill = (
      <div className="volume-boundary-pill" data-animated={motion}>
        {message}
      </div>
    )
  }

  return (
    <div
      className="volume-boundary-overlay"
      data-chrome-visible={chromeVisible ? '' : undefined}
      ref={overlay}
      style={{
        paddingTop:
          top === undefined
            ? undefined
            : `calc(env(safe-area-inset-top, 0px) + ${top}px)`,
        paddingBottom:
          bottom === undefined
            ? undefined
            : `calc(env(safe-area-inset-bottom, 0px) + ${bottom}px)`,
      }}
    >
      {pill && (
        <div
          className="volume-boundary-pill-anchor"
          data-ring="controls"
          ref={pillAnchor}
          style={{ left: center?.x, top: center?.y }}
        >
          {pill}
        </div>
      )}
      <div role="status" aria-live="polite" className="visually-hidden">
        {message}
      </div>
    </div>
  )
}

export interface VolumeLoadingPillProps {
  label: string
  /** Height of the open bottom chrome, excluding the safe area and gap. */
  bottomClearance?: number
  onCancel: () => void
}

export function VolumeLoadingPill({
  label,
  bottomClearance,
  onCancel,
}: VolumeLoadingPillProps): ReactNode {
  const bottom = withChromeGap(bottomClearance)
  return (
    <div
      className="volume-boundary-pill volume-boundary-loading"
      style={
        bottom === undefined
          ? undefined
          : ({
              '--volume-loading-bottom-clearance': `${bottom}px`,
            } as CSSProperties)
      }
    >
      <span aria-hidden="true" className="volume-boundary-spinner" />
      <span role="status">{`Opening ${label}…`}</span>
      <button
        type="button"
        className="volume-boundary-cancel"
        onClick={onCancel}
      >
        Cancel
      </button>
    </div>
  )
}
