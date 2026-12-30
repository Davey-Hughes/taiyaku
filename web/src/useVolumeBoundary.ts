import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from 'react'
import {
  type Narrow,
  oneSeries,
  sameNarrow,
  type WorkCard,
  type WorkDetail,
} from './library'
import {
  type AdjacentVolumeHint,
  type AdjacentVolumes,
  type ReaderMediaKind,
  resolveAdjacentVolumes,
  volumeShortLabel,
} from './nextVolume'
import {
  ARM_DURATION_MS,
  attemptBoundary,
  confirmArmedBoundary,
  disarmBoundary,
  initialBoundaryMachine,
  SERIES_EDGE_DURATION_MS,
  type VolumeBoundaryAnchor,
  type VolumeBoundaryBannerState,
  type VolumeBoundaryDirection,
  type VolumeBoundaryInteraction,
} from './volumeBoundary'

export interface VolumeTransitionRequest {
  readonly direction: VolumeBoundaryDirection
  readonly hint: AdjacentVolumeHint
  readonly commitOutgoing: () => void
  /** Height of the outgoing reader's open bottom chrome, excluding the safe area and gap. */
  readonly bottomClearance?: number
}

interface SeriesRequest {
  id: number
  narrow: Narrow | undefined
}

type SeriesAnswer = { request: SeriesRequest } & (
  | { status: 'ready'; works: WorkCard[] }
  | { status: 'failed' }
)

interface BoundaryDisplay {
  readonly bannerState: VolumeBoundaryBannerState
  readonly anchor: VolumeBoundaryAnchor | undefined
}

const HIDDEN: BoundaryDisplay = {
  bannerState: { kind: 'hidden' },
  anchor: undefined,
}

export function useVolumeBoundary({
  work,
  kind,
  detail,
  activeEditionKey,
  staged,
  disabled,
  narrow,
  onConfirm,
  canConfirmArmed,
}: {
  work: string
  kind: ReaderMediaKind
  /** Undefined while pending; null if the work detail request failed. */
  detail: WorkDetail | null | undefined
  activeEditionKey: string | undefined
  staged: boolean
  disabled: boolean
  narrow?: Narrow
  onConfirm: (
    direction: VolumeBoundaryDirection,
    hint: AdjacentVolumeHint,
  ) => void
  /** Asked with the gesture that armed the offer, whose edge tolerance applies. */
  canConfirmArmed?: (
    direction: VolumeBoundaryDirection,
    armedBy: VolumeBoundaryInteraction,
  ) => boolean
}): BoundaryDisplay & {
  /** `undefined` while the next neighbor is still being resolved. */
  readonly hasNext: boolean | undefined
  readonly attempt: (
    direction: VolumeBoundaryDirection,
    interaction: VolumeBoundaryInteraction,
    anchor?: VolumeBoundaryAnchor,
  ) => void
  readonly confirmArmed: () => void
  readonly disarm: () => void
} {
  const current = detail?.slug === work ? detail : undefined
  const seriesId = current?.series?.id
  // Kept by value: a caller can hand the same narrowing as a new object at
  // each render, and the read and the disarm below would take each for a
  // move to another library.
  const [kept, keep] = useState(narrow)
  if (!sameNarrow(kept, narrow)) keep(narrow)
  const scope = sameNarrow(kept, narrow) ? kept : narrow
  const request = useMemo(
    () =>
      staged || seriesId === undefined
        ? undefined
        : { id: seriesId, narrow: scope },
    [staged, seriesId, scope],
  )
  const [answer, setAnswer] = useState<SeriesAnswer>()
  useEffect(() => {
    if (!request) return
    let relevant = true
    void oneSeries(request.id, request.narrow).then(
      ({ works }) => {
        if (relevant) setAnswer({ request, status: 'ready', works })
      },
      () => {
        if (relevant) setAnswer({ request, status: 'failed' })
      },
    )
    return () => {
      relevant = false
    }
  }, [request])

  const resolved = answer?.request === request ? answer : undefined
  const seriesStatus =
    current?.series === null ? 'ready' : (resolved?.status ?? 'loading')
  const adjacent = useMemo<AdjacentVolumes | undefined>(() => {
    if (!current || seriesStatus === 'loading') return undefined
    const fromSeries =
      resolved?.status === 'ready'
        ? resolveAdjacentVolumes(work, resolved.works, kind, activeEditionKey)
        : undefined
    return (
      fromSeries ?? {
        currentShortLabel: volumeShortLabel(current),
        startsSeries: false,
        endsSeries: false,
      }
    )
  }, [current, seriesStatus, resolved, work, kind, activeEditionKey])

  // Input can arrive twice before React paints; both attempts must see the
  // same machine even when the banner's render is still queued.
  const machine = useRef(initialBoundaryMachine())
  const timer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined)
  const [display, setDisplay] = useState(HIDDEN)
  const clearTimer = useCallback(() => {
    clearTimeout(timer.current)
    timer.current = undefined
  }, [])
  const disarm = useCallback(() => {
    clearTimer()
    machine.current = disarmBoundary()
    setDisplay(HIDDEN)
  }, [clearTimer])

  // biome-ignore lint/correctness/useExhaustiveDependencies: A new reader context invalidates the armed target even if the callbacks have not changed.
  useLayoutEffect(() => {
    disarm()
    return clearTimer
  }, [
    work,
    kind,
    seriesId,
    scope,
    activeEditionKey,
    staged,
    disabled,
    disarm,
    clearTimer,
  ])

  const attempt = useCallback(
    (
      direction: VolumeBoundaryDirection,
      interaction: VolumeBoundaryInteraction,
      anchor?: VolumeBoundaryAnchor,
    ) => {
      if (disabled || staged || !adjacent) return
      const result = attemptBoundary(machine.current, {
        direction,
        target: adjacent[direction],
        currentShortLabel: adjacent.currentShortLabel,
        inSeries:
          direction === 'next' ? adjacent.endsSeries : adjacent.startsSeries,
        interaction,
        now: Date.now(),
      })
      if (result.action.kind === 'ignored') return
      if (result.action.kind === 'confirmed') {
        disarm()
        onConfirm(result.action.direction, result.action.hint)
        return
      }
      clearTimer()
      machine.current = result.machine
      setDisplay({ bannerState: result.machine.state, anchor })
      timer.current = setTimeout(
        disarm,
        result.action.kind === 'armed'
          ? ARM_DURATION_MS
          : SERIES_EDGE_DURATION_MS,
      )
    },
    [adjacent, clearTimer, disabled, disarm, onConfirm, staged],
  )

  const confirmArmed = useCallback(() => {
    if (disabled || staged || !adjacent) return
    const { confirmed } = confirmArmedBoundary(machine.current)
    if (!confirmed) return
    disarm()
    if (canConfirmArmed?.(confirmed.direction, confirmed.interaction) !== false)
      onConfirm(confirmed.direction, confirmed.hint)
  }, [adjacent, canConfirmArmed, disabled, disarm, onConfirm, staged])

  const hasNext = adjacent
    ? adjacent.next !== undefined
    : detail === null
      ? false
      : undefined
  return { ...display, hasNext, attempt, confirmArmed, disarm }
}
