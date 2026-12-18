import { type ReactNode, useContext, useEffect, useState } from 'react'
import {
  askScanFeed,
  type Batch,
  fingerprintJob,
  matchJob,
  type ProposalUpdate,
  stepLine,
  useScanFeed,
  useScanFeedFailed,
} from './scanFeed'
import {
  type ProposalNotice,
  ProposalProcessingContext,
  useDocumentPaint,
} from './shell'

const COMPLETION_NOTICE_MS = 4000

function subjectOf(
  first: number,
  through: number,
  local: ReadonlyMap<number, string>,
) {
  if (first === through) return local.get(through) ?? '1 proposal'
  return `${through - first + 1} proposals`
}

function failedBatch(update: ProposalUpdate | undefined): Batch | undefined {
  if (update?.phase !== 'failed') return undefined
  return [update.problem, update.latest].find(
    (batch): batch is Batch =>
      batch !== null &&
      batch.outcome !== 'updated' &&
      batch.through === update.requested &&
      batch.through > update.completed,
  )
}

function completedBaseline(update: ProposalUpdate | undefined) {
  return Math.max(update?.completed ?? 0, update?.startup_completed ?? 0)
}

/** The shell's status lives above the page slot, which a reader can replace. */
export function ProposalProcessing({
  adminId,
  shellVisible,
  children,
}: {
  adminId: number | undefined
  shellVisible: boolean
  children: ReactNode
}) {
  const admin = adminId !== undefined
  const feed = useScanFeed(admin)
  const failed = useScanFeedFailed(admin)
  const [acceptances, setAcceptances] = useState<{
    adminId: number | undefined
    titles: ReadonlyMap<number, string>
  }>(() => ({ adminId, titles: new Map() }))
  const [seen, setSeen] = useState<ProposalUpdate>()
  const [completion, setCompletion] = useState<{
    before: string
    subject: string
    sequence?: number
    shown: boolean
  }>()
  const [dismissedReport, dismissReport] = useState<string>()

  const local = acceptances.titles
  const snapshot = feed?.proposal_update
  const localThrough = Math.max(0, ...local.keys())
  const behind = snapshot !== undefined && snapshot.requested < localThrough
  const update = failed || behind ? undefined : snapshot
  const missing = feed !== undefined && snapshot === undefined
  const unavailable = failed || missing
  const active = update?.phase === 'waiting' || update?.phase === 'applying'

  if (acceptances.adminId !== adminId) {
    // An account change drops the tab's titles and notices without remounting
    // the underlying page or reader.
    setAcceptances({ adminId, titles: new Map() })
    setSeen(undefined)
    setCompletion(undefined)
    dismissReport(undefined)
  } else if (update !== undefined && update !== seen) {
    const batch = update.latest
    const savedHere =
      batch !== null &&
      [...local.keys()].some(
        (sequence) => sequence >= batch.first && sequence <= batch.through,
      )
    // A first read is the baseline unless it includes a decision saved in
    // this tab. A local refresh of startup history is also baseline.
    const observed =
      seen === undefined
        ? savedHere
        : update.completed >
          Math.max(completedBaseline(seen), update.startup_completed ?? 0)
    if (
      !active &&
      batch?.outcome === 'updated' &&
      batch.through === update.completed &&
      observed
    ) {
      setCompletion({
        before:
          batch.messages.length === 0
            ? 'Library updated after accepting '
            : 'Library updated with warnings after accepting ',
        subject: subjectOf(batch.first, batch.through, local),
        sequence: batch.first === batch.through ? batch.through : undefined,
        shown: shellVisible,
      })
    }
    setSeen(update)
    const titles = [...local].filter(
      ([sequence]) =>
        sequence > update.completed || sequence === completion?.sequence,
    )
    if (titles.length !== local.size) {
      setAcceptances({
        adminId,
        titles: new Map(titles),
      })
    }
  } else if (shellVisible && completion?.shown === false) {
    setCompletion({ ...completion, shown: true })
  }
  if (
    completion !== undefined &&
    (unavailable || behind || active || update?.phase === 'failed')
  ) {
    setCompletion(undefined)
  }

  const shownCompletion = completion?.shown ? completion : undefined
  useEffect(() => {
    if (shownCompletion === undefined) return
    const timeout = setTimeout(
      () => setCompletion(undefined),
      COMPLETION_NOTICE_MS,
    )
    return () => clearTimeout(timeout)
  }, [shownCompletion])

  const recordAcceptance = (sequence: number, title: string) => {
    setAcceptances((current) =>
      current.adminId === adminId
        ? { adminId, titles: new Map(current.titles).set(sequence, title) }
        : current,
    )
    void askScanFeed(true)
  }

  const activeFailure = failedBatch(update)
  let phaseNotice: ProposalNotice | undefined
  if (unavailable) {
    phaseNotice = { before: 'Proposal processing status unavailable' }
  } else if (behind || (snapshot === undefined && localThrough > 0)) {
    phaseNotice = {
      before: '',
      subject: subjectOf(
        (seen === undefined && snapshot === undefined
          ? localThrough - local.size
          : Math.max(completedBaseline(seen), completedBaseline(snapshot))) + 1,
        localThrough,
        local,
      ),
      after: ' · Accepted — waiting to apply',
    }
  } else if (active) {
    phaseNotice = {
      before: '',
      subject: subjectOf(
        completedBaseline(update) + 1,
        update.applying_through ?? update.requested,
        local,
      ),
      after:
        update.phase === 'applying'
          ? ' · Applying edition changes…'
          : ' · Accepted — waiting to apply',
    }
  } else if (update?.phase === 'failed') {
    phaseNotice = {
      before:
        activeFailure?.outcome === 'refresh_failed'
          ? 'Store updated · Catalog refresh failed'
          : activeFailure?.outcome === 'derive_failed'
            ? 'Rule saved · Library may be partly updated'
            : 'Proposal update failed',
    }
  } else if (completion !== undefined) {
    const { before, sequence, subject } = completion
    const title =
      (sequence === undefined ? undefined : local.get(sequence)) ?? subject
    phaseNotice = {
      before,
      subject: title,
      announcement: title === subject ? undefined : `${before}${subject}`,
    }
  }

  const libraryActivity = active
    ? [fingerprintJob(feed), matchJob(feed)].flatMap((job) =>
        job === undefined ? [] : [stepLine(job)],
      )
    : []

  return (
    <ProposalProcessingContext.Provider
      value={
        admin
          ? {
              recordAcceptance,
              notice: phaseNotice,
              libraryActivity,
              problem: missing
                ? null
                : (activeFailure ?? seen?.problem ?? null),
              retryThrough: update?.retryable_through ?? undefined,
              dismissedReport,
              dismissReport,
            }
          : undefined
      }
    >
      {children}
    </ProposalProcessingContext.Provider>
  )
}

export function ProposalStatus({ inert = false }: { inert?: boolean } = {}) {
  const processing = useContext(ProposalProcessingContext)
  const documentPaint = useDocumentPaint()
  if (processing === undefined) return null
  // The page slot may hydrate after the live feed has already changed.
  const notice = documentPaint ? undefined : processing.notice
  const libraryActivity = documentPaint ? [] : processing.libraryActivity
  const active = notice !== undefined || libraryActivity.length > 0
  return (
    <div
      className="proposal-status"
      data-active={active ? '' : undefined}
      inert={inert}
    >
      {/* A late accept response can supply a title without a new announcement. */}
      <div role="status" className="visually-hidden">
        {notice?.announcement ??
          `${notice?.before ?? ''}${notice?.subject ?? ''}${notice?.after ?? ''}`}
      </div>
      <div
        className="proposal-status-line"
        aria-hidden={notice?.announcement === undefined}
      >
        {notice?.before}
        {notice?.subject !== undefined && (
          <span className="proposal-status-subject" title={notice.subject}>
            {notice.subject}
          </span>
        )}
        {notice?.after}
      </div>
      {libraryActivity.length > 0 && (
        <div className="proposal-library-progress">
          Library · {libraryActivity.join(' · ')}
        </div>
      )}
    </div>
  )
}
