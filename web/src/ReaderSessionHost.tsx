import {
  type ReactNode,
  startTransition,
  useCallback,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import {
  generatePath,
  type Location,
  Navigate,
  parsePath,
  UNSAFE_NavigationContext,
  useLocation,
  useNavigate,
  useParams,
} from 'react-router'
import {
  BENEATH,
  BENEATH_ADDRESS,
  CAME_FROM,
  beneathAddress,
  type Destination,
  isFromWork,
  useBack,
} from './back'
import { readsSeriesUnder } from './browseModule'
import { bottomChromeClearance } from './bars'
import { ReaderFullscreen, useFullscreen } from './fullscreen'
import { BOOK_READER_PATH, COMIC_READER_PATH, ReaderDrawn } from './keptPage'
import { type Narrow, narrowParam, type WorkDetail } from './library'
import type { ReaderMediaKind } from './nextVolume'
import { type LoadFailure, ReaderFailureMessage } from './ReaderFailed'
import { parseReaderTarget, type VolumeHandoff } from './reading'
import type { VolumeTransitionRequest } from './useVolumeBoundary'
import { LOADING_PILL_DELAY_MS } from './volumeBoundary'
import { VolumeLoadingPill } from './VolumeBoundaryBanner'

export interface ReaderHostProps {
  work: string
  onLeave: () => void
  leaveTo: Destination
  leavesToSeries: boolean
  onSeries: (series: WorkDetail['series']) => void
  putsSeriesUnder: boolean
  onDrawn: () => void
  /** The library or group the page beneath the reader is narrowed to. */
  narrow?: Narrow
  staged?: boolean
  inputLocked?: boolean
  handoff?: VolumeHandoff
  onReady?: () => void
  onStageError?: (failure: LoadFailure) => void
  onVolumeTransition?: (request: VolumeTransitionRequest) => void
  /** The address names a book's edition: leave for the book reader. */
  onBookEdition?: (edition: string) => void
}

interface ReaderSlot {
  id: number
  work: string
  handoff?: VolumeHandoff
}

interface ActiveSlot extends ReaderSlot {
  putsSeriesUnder: boolean
  seriesPage?: string
  /** Its address is being replaced by the book reader's. */
  leaving?: boolean
}

interface StagingSlot extends ReaderSlot {
  fromKey: string
  request: VolumeTransitionRequest
}

interface HandoffError {
  failure: LoadFailure
  slot: StagingSlot
}

const ignore = () => {}

export function ReaderSessionHost({
  kind,
  draw,
}: {
  kind: ReaderMediaKind
  draw: (props: ReaderHostProps) => ReactNode
}): ReactNode {
  const { work } = useParams()
  if (!work) return <Navigate to="/" replace />
  return <ReaderSlots key={kind} kind={kind} urlWork={work} draw={draw} />
}

function ReaderSlots({
  kind,
  urlWork,
  draw,
}: {
  kind: ReaderMediaKind
  urlWork: string
  draw: (props: ReaderHostProps) => ReactNode
}) {
  const location = useLocation()
  const navigate = useNavigate()
  const { navigator } = useContext(UNSAFE_NavigationContext)
  // The history can move before React commits the new location.
  const history =
    'location' in navigator ? (navigator as { location: Location }) : undefined
  const onDrawn = useContext(ReaderDrawn)
  const address = beneathAddress(location.state)
  const beneath = narrowParam(
    new URLSearchParams(address && parsePath(address).search),
  )
  const narrow = beneath === 'invalid' ? undefined : beneath
  const nextSlotId = useRef(2)
  const [lastEntryKey, setLastEntryKey] = useState(location.key)
  const [lastSearch, setLastSearch] = useState(location.search)
  const [active, setActive] = useState<ActiveSlot>(() => ({
    id: 1,
    work: urlWork,
    putsSeriesUnder:
      readsSeriesUnder() && !isFromWork(location.key, location.state),
    handoff: parseReaderTarget(location.search),
  }))
  const [staging, setStaging] = useState<StagingSlot>()
  const [loadingVisible, setLoadingVisible] = useState(false)
  const [loadingClearance, setLoadingClearance] = useState<number>()
  const activeReader = useRef<HTMLDivElement>(null)
  const [handoffError, setHandoffError] = useState<HandoffError>()
  // Readiness, errors and cancellation can race before React renders again.
  const pending = useRef<StagingSlot>(undefined)
  const activeId = useRef<number>(undefined)
  // The slot leaving for the book reader, known before `leaving` is drawn.
  const leavingId = useRef<number>(undefined)

  // A queued promotion can be superseded by navigation to the outgoing work.
  const newWork = active.work !== urlWork
  const nextTarget = parseReaderTarget(location.search)
  const targetChanged =
    !newWork &&
    lastEntryKey !== location.key &&
    lastSearch !== location.search &&
    nextTarget !== undefined
  if (newWork || lastEntryKey !== location.key) {
    setLastEntryKey(location.key)
    setLastSearch(location.search)
    if (newWork || targetChanged) {
      setActive({
        id: nextSlotId.current,
        work: urlWork,
        putsSeriesUnder:
          readsSeriesUnder() && !isFromWork(location.key, location.state),
        handoff: nextTarget,
      })
    }
    const attempt = staging ?? handoffError?.slot
    if (attempt && (newWork || attempt.fromKey !== location.key)) {
      setStaging(undefined)
      setLoadingVisible(false)
      setHandoffError(undefined)
    }
  }

  useLayoutEffect(() => {
    activeId.current = active.id
    nextSlotId.current = Math.max(nextSlotId.current, active.id + 1)
    return () => {
      activeId.current = undefined
      pending.current = undefined
    }
  }, [active.id])
  useLayoutEffect(() => {
    if (!staging) pending.current = undefined
  }, [staging])

  const stopStaging = useCallback(() => {
    pending.current = undefined
    setStaging(undefined)
    setLoadingVisible(false)
  }, [])
  const cancel = useCallback(() => {
    stopStaging()
    setHandoffError(undefined)
  }, [stopStaging])

  const locked = staging !== undefined || handoffError !== undefined
  const fullscreen = useFullscreen({ escapeEnabled: !locked })
  useLayoutEffect(() => {
    if (!locked) return
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return
      event.preventDefault()
      event.stopImmediatePropagation()
      cancel()
    }
    // Browser Back can begin before its location has reached React.
    window.addEventListener('popstate', cancel, true)
    window.addEventListener('keydown', onKeyDown, true)
    return () => {
      window.removeEventListener('popstate', cancel, true)
      window.removeEventListener('keydown', onKeyDown, true)
    }
  }, [cancel, locked])

  useEffect(() => {
    if (!staging) return
    const timer = window.setTimeout(() => {
      if (pending.current === staging) setLoadingVisible(true)
    }, LOADING_PILL_DELAY_MS)
    return () => window.clearTimeout(timer)
  }, [staging])

  useLayoutEffect(() => {
    if (!staging || !loadingVisible) return
    const reader = activeReader.current
    const hud = reader?.querySelector('.reader-bottom-bar')
    const measure = () => setLoadingClearance(bottomChromeClearance(reader))
    measure()
    if (!hud || typeof ResizeObserver === 'undefined') return
    const size = new ResizeObserver(measure)
    size.observe(hud, { box: 'border-box' })
    return () => size.disconnect()
  }, [staging, loadingVisible])

  const { word, phrase, go, toSeries } = useBack(
    active.seriesPage,
    active.putsSeriesUnder,
    // The book reader's address may wait on its code: a series page put under
    // this reader meanwhile would bring this reader's address back.
    locked || active.leaving === true,
  )
  const leaveTo = { word, phrase }
  /** The history's entry, unless it has moved from the address on screen. */
  const entryOnScreen = () => {
    const entry = history?.location ?? location
    return entry.pathname === location.pathname &&
      entry.search === location.search &&
      entry.hash === location.hash
      ? entry
      : undefined
  }
  const start = (request: VolumeTransitionRequest) => {
    if (pending.current || activeId.current !== active.id) return
    const from = entryOnScreen()
    if (!from) return
    const slot: StagingSlot = {
      id: nextSlotId.current++,
      work: request.hint.slug,
      fromKey: from.key,
      handoff: {
        carriedEdition: request.hint.carriedEditionKey,
        comicEditionKeys: request.hint.comicEditionKeys,
        landAtEnd: request.direction === 'previous',
      },
      request,
    }
    pending.current = slot
    setHandoffError(undefined)
    setStaging(slot)
  }

  const leaveForBook = (slot: ReaderSlot, edition: string) => {
    if (leavingId.current === slot.id || activeId.current !== slot.id) return
    const from = entryOnScreen()
    if (!from) return
    leavingId.current = slot.id
    setActive((current) =>
      current.id === slot.id ? { ...current, leaving: true } : current,
    )
    // The entry's whole state goes with it: the marks in it say what is under
    // the entry and where its way back goes, which the replace leaves as it is.
    void navigate(
      `${generatePath(BOOK_READER_PATH, { work: slot.work })}?edition=${encodeURIComponent(edition)}`,
      { replace: true, state: from.state },
    )
  }

  const finishStaging = (slot: StagingSlot) => {
    if (pending.current !== slot) return undefined
    const current = history?.location ?? location
    if (current.key === slot.fromKey) {
      pending.current = undefined
      return current
    }
    stopStaging()
  }

  const promote = (slot: StagingSlot) => {
    const from = finishStaging(slot)
    if (!from) return
    slot.request.commitOutgoing()
    const { id, work, handoff } = slot
    const {
      [BENEATH]: beneath,
      [BENEATH_ADDRESS]: address,
      [CAME_FROM]: cameFrom,
    } = from.state ?? {}
    // The promoted reader's first draw belongs to the new history entry.
    startTransition(() => {
      stopStaging()
      setActive((outgoing) => ({ ...outgoing, id, work, handoff }))
      void navigate(
        generatePath(kind === 'book' ? BOOK_READER_PATH : COMIC_READER_PATH, {
          work,
        }),
        {
          replace: true,
          state: {
            [BENEATH]: beneath,
            [BENEATH_ADDRESS]: address,
            ...(cameFrom !== undefined ? { [CAME_FROM]: cameFrom } : {}),
          },
        },
      )
    })
  }

  const stageError = (slot: StagingSlot, failure: LoadFailure) => {
    if (!finishStaging(slot)) return
    stopStaging()
    setHandoffError({ failure, slot })
  }

  // Keep the comic's black route ground even before its lazy child draws.
  const activeClassName = kind === 'comic' ? 'reader-route' : undefined
  const drawSlot = (slot: ReaderSlot, stage?: StagingSlot) => (
    <div
      key={slot.id}
      ref={stage ? undefined : activeReader}
      className={stage ? 'reader-stage-hidden' : activeClassName}
      aria-hidden={stage ? true : undefined}
      inert={locked}
      style={{ height: '100%', pointerEvents: locked ? 'none' : undefined }}
    >
      {draw({
        work: slot.work,
        onLeave: locked
          ? ignore
          : () => {
              if (!pending.current && activeId.current === slot.id) go()
            },
        leaveTo,
        leavesToSeries: toSeries,
        onSeries: stage
          ? ignore
          : (series) => {
              if (leavingId.current === slot.id) return
              const seriesPage =
                series === null ? undefined : `/series/${series.id}`
              setActive((current) =>
                current.id === slot.id && current.seriesPage !== seriesPage
                  ? { ...current, seriesPage }
                  : current,
              )
            },
        putsSeriesUnder: active.putsSeriesUnder,
        onDrawn: stage ? ignore : onDrawn,
        narrow,
        staged: stage !== undefined,
        inputLocked: locked,
        handoff: slot.handoff,
        onReady: stage && (() => promote(stage)),
        onStageError: stage && ((failure) => stageError(stage, failure)),
        onVolumeTransition: locked ? undefined : start,
        onBookEdition:
          stage || kind === 'book'
            ? undefined
            : (edition) => leaveForBook(slot, edition),
      })}
    </div>
  )

  return (
    <ReaderFullscreen value={fullscreen}>
      {[drawSlot(active), staging && drawSlot(staging, staging)]}
      {staging && loadingVisible && (
        <VolumeLoadingPill
          label={staging.request.hint.targetShortLabel}
          bottomClearance={loadingClearance ?? staging.request.bottomClearance}
          onCancel={cancel}
        />
      )}
      {handoffError && (
        <HandoffErrorDialog
          error={handoffError}
          leavePhrase={phrase}
          onCancel={cancel}
          onRetry={() => start(handoffError.slot.request)}
          onLeave={go}
        />
      )}
    </ReaderFullscreen>
  )
}

function HandoffErrorDialog({
  error,
  leavePhrase,
  onCancel,
  onRetry,
  onLeave,
}: {
  error: HandoffError
  leavePhrase: string
  onCancel: () => void
  onRetry: () => void
  onLeave: () => void
}) {
  const id = useId()
  const back = useRef<HTMLButtonElement>(null)
  useLayoutEffect(() => back.current?.focus(), [])
  return (
    <div className="handoff-error-backdrop">
      <div
        className="handoff-error-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby={id}
      >
        <h2 id={id}>
          Could not open {error.slot.request.hint.targetShortLabel}
        </h2>
        <p role="alert">
          <ReaderFailureMessage failure={error.failure} />
        </p>
        <button
          type="button"
          className="reader-button"
          ref={back}
          onClick={onCancel}
        >
          Back to {error.slot.request.hint.currentShortLabel}
        </button>
        <button type="button" className="reader-button" onClick={onRetry}>
          Try again
        </button>
        <button type="button" className="reader-button" onClick={onLeave}>
          Back to {leavePhrase || 'library'}
        </button>
      </div>
    </div>
  )
}
