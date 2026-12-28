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
  type DecisionKind,
  type ProposalNotice,
  ProposalProcessingContext,
  useDocumentPaint,
} from './shell'

const COMPLETION_NOTICE_MS = 4000

interface Decision {
  kind: DecisionKind
  title: string
}

const DECISION_WORDS: Record<
  DecisionKind,
  { several: string; saved: string; updated: string }
> = {
  proposal: { several: 'proposals', saved: 'Accepted', updated: 'accepting ' },
  suggestion: {
    several: 'align suggestions',
    saved: 'Accepted',
    updated: 'accepting ',
  },
  undo: {
    several: 'align suggestions',
    saved: 'Accept undone',
    updated: 'undoing the accept of ',
  },
}

/**
 * The words for the decisions `first` to `through`. The feed numbers them and
 * does not say what each was, so unless this tab saved them all, and all of
 * one kind, they are only "decisions".
 */
function wordsFor(
  first: number,
  through: number,
  local: ReadonlyMap<number, Decision>,
) {
  const several = through - first + 1
  const [one, ...others] = [...local].flatMap(([sequence, decision]) =>
    sequence >= first && sequence <= through ? [decision] : [],
  )
  if (
    one === undefined ||
    others.length + 1 < several ||
    others.some(({ kind }) => kind !== one.kind)
  )
    return {
      kind: undefined,
      subject: several === 1 ? '1 decision' : `${several} decisions`,
      saved: 'Saved',
      updated: '',
    }
  const words = DECISION_WORDS[one.kind]
  return {
    ...words,
    kind: one.kind,
    subject: several === 1 ? one.title : `${several} ${words.several}`,
  }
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
    decisions: ReadonlyMap<number, Decision>
  }>(() => ({ adminId, decisions: new Map() }))
  const [seen, setSeen] = useState<ProposalUpdate>()
  const [completion, setCompletion] = useState<{
    before: string
    updated: string
    subject: string
    sequence?: number
    shown: boolean
  }>()
  const [dismissedReport, dismissReport] = useState<string>()

  const local = acceptances.decisions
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
    setAcceptances({ adminId, decisions: new Map() })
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
      const { updated, subject } = wordsFor(batch.first, batch.through, local)
      setCompletion({
        before:
          batch.messages.length === 0
            ? 'Library updated after '
            : 'Library updated with warnings after ',
        updated,
        subject,
        sequence: batch.first === batch.through ? batch.through : undefined,
        shown: shellVisible,
      })
    }
    setSeen(update)
    const decisions = [...local].filter(
      ([sequence]) =>
        sequence > update.completed ||
        sequence === completion?.sequence ||
        // The report outlives the retry that clears it, and is worded by these.
        (update.problem !== null &&
          sequence >= update.problem.first &&
          sequence <= update.problem.through),
    )
    if (decisions.length !== local.size) {
      setAcceptances({
        adminId,
        decisions: new Map(decisions),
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

  const recordAcceptance = (
    sequence: number,
    title: string,
    kind: DecisionKind = 'proposal',
  ) => {
    setAcceptances((current) =>
      current.adminId === adminId
        ? {
            adminId,
            decisions: new Map(current.decisions).set(sequence, {
              kind,
              title,
            }),
          }
        : current,
    )
    void askScanFeed(true)
  }

  const activeFailure = failedBatch(update)
  let phaseNotice: ProposalNotice | undefined
  if (unavailable) {
    phaseNotice = {
      before: [...local.values()].every(({ kind }) => kind === 'proposal')
        ? 'Proposal processing status unavailable'
        : 'Library update status unavailable',
    }
  } else if (behind || (snapshot === undefined && localThrough > 0)) {
    const { subject, saved } = wordsFor(
      (seen === undefined && snapshot === undefined
        ? localThrough - local.size
        : Math.max(completedBaseline(seen), completedBaseline(snapshot))) + 1,
      localThrough,
      local,
    )
    phaseNotice = {
      before: '',
      subject,
      after: ` · ${saved} — waiting to apply`,
    }
  } else if (active) {
    const { subject, saved } = wordsFor(
      completedBaseline(update) + 1,
      update.applying_through ?? update.requested,
      local,
    )
    phaseNotice = {
      before: '',
      subject,
      after:
        update.phase === 'applying'
          ? ' · Applying edition changes…'
          : ` · ${saved} — waiting to apply`,
    }
  } else if (update?.phase === 'failed') {
    const proposals =
      wordsFor(completedBaseline(update) + 1, update.requested, local).kind ===
      'proposal'
    phaseNotice = {
      before:
        activeFailure?.outcome === 'refresh_failed'
          ? 'Store updated · Catalog refresh failed'
          : activeFailure?.outcome === 'derive_failed'
            ? `${proposals ? 'Rule' : 'Decision'} saved · Library may be partly updated`
            : `${proposals ? 'Proposal' : 'Library'} update failed`,
    }
  } else if (completion !== undefined) {
    const { before, updated, sequence, subject } = completion
    const now =
      sequence !== undefined && local.has(sequence)
        ? wordsFor(sequence, sequence, local)
        : completion
    phaseNotice = {
      before: `${before}${now.updated}`,
      subject: now.subject,
      announcement:
        now.subject === subject ? undefined : `${before}${updated}${subject}`,
    }
  }

  const libraryActivity = active
    ? [fingerprintJob(feed), matchJob(feed)].flatMap((job) =>
        job === undefined ? [] : [stepLine(job)],
      )
    : []

  const problem = missing ? null : (activeFailure ?? seen?.problem ?? null)

  return (
    <ProposalProcessingContext.Provider
      value={
        admin
          ? {
              recordAcceptance,
              notice: phaseNotice,
              libraryActivity,
              problem,
              problemKind:
                problem === null
                  ? undefined
                  : wordsFor(problem.first, problem.through, local).kind,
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
