/**
 * The proposals inbox — spec C3 §3, §4 and §7.
 *
 * **A scannable list, not a one-at-a-time queue.** With dozens of proposals
 * that are mostly one kind, the point of this screen is letting a person
 * *see* that — the per-kind tab counts are the overview spec C3 chose over a
 * triage loop, so the question most of them ask can be answered once, as a
 * widened rule, instead of once per proposal. The tabs read `counts` from
 * `curation.ts`'s `Inbox`, which is computed within whichever state this
 * screen asks for and *not* narrowed by the `kind` filter — each tab counts
 * its own total regardless of which one is currently selected.
 *
 * **Open by default, and the other two states one press away (O72).** An
 * inbox is exactly the set of proposals still waiting on a decision, so
 * `open` is what the screen lands on: mixing accepted and dismissed rows into
 * that list would leave nothing to sort them apart by. Spec C3 §4 asks for
 * the rest all the same — "accepted and dismissed proposals stay listed under
 * their own filters. A dismissal you disagree with later is a thing you have
 * to be able to find." The state control is those filters.
 *
 * **The header, the tab counts and the empty states all read within the
 * state the list on screen was fetched for**, because `counts` does: the
 * server counts within the state the request carried. So the header says "2
 * dismissed" rather than "2 open" over a list of dismissals, and an empty
 * dismissed list says nothing has been dismissed rather than that there is
 * nothing to answer. **That is the answer's state, not the pressed
 * control's**, and the two differ for as long as a request is on its way:
 * reading the control, pressing Dismissed over 37 open proposals would draw
 * "37 dismissed" above the open rows until the dismissed list landed. The
 * alternative — emptying the list the moment a state is pressed — was not
 * taken: it blanks the screen on every switch, and its header would still
 * need a word for "nothing loaded", where this one only ever describes rows
 * actually on screen.
 *
 * **What a row lets a person do is the row's business, not this screen's.**
 * `ProposalRow` reads its own proposal's `state`: an open row offers Dismiss,
 * a dismissed one Reopen, and an accepted one nothing — O74 is why there is
 * no Undo, since un-accepting leaves what the rule derived standing.
 *
 * **The score threshold defaults to 1, not 0.** The scale is `{0, 1, 2, 3}`;
 * 0 means "the suffix matches no edition word and the volume counts differ",
 * the measured false-positive shape. "Show weak proposals" drops the
 * threshold to 0 rather than filtering anything out permanently — a weak
 * proposal must stay reachable, never suppressed.
 *
 * **The state control, the kind tabs and the threshold are independent
 * filters.** Each control sets its own piece of state and touches no other, so
 * selecting a kind cannot silently change what the threshold is, revealing
 * weak proposals cannot silently drop back to every kind, and moving to
 * another state keeps both. `Proposals.test.tsx` asserts the
 * whole filter object on each click rather than the one field the click was
 * about, which is what makes that independence testable.
 *
 * One row expanded at a time, `useState<number | null>` rather than a set of
 * ids: this screen owns which row is open and `ProposalRow` owns what an open
 * row draws, so the evidence — two sides of pages, paths, facts and reasons —
 * is fetched by the row that is being judged rather than by the list.
 *
 * **The collapsed line is a `<div>` holding a disclosure `<button>`, not one
 * big `<button>`.** Dismiss or Reopen can sit *in* that line beside it, and an
 * interactive descendant of a `<button>` is invalid HTML — so the wrapper is
 * a plain element and the disclosure control is one child of it, leaving room
 * for siblings. The whole line is not clickable; the disclosure button is,
 * and it carries the `aria-expanded` that names what it does.
 *
 * **`reload` invalidates every proposals read in the shared store.**
 * Accepting, dismissing, or reopening a proposal changes both this list and
 * Shell's open count (`OPEN_PROPOSALS`), and may make cached tabs stale; `reload`
 * is what each row is handed as `onChanged`, and the failure banner's Retry is
 * its other caller.
 *
 * **The Align tab lists pairs of volumes, not proposals** (align suggestions
 * spec §9). `counts` carries them under `align`, so the header, All and the
 * sidebar's badge count them, while their rows are a read of their own that
 * `AlignSuggestions` draws. All's list therefore cannot hold every row it
 * counts, so a line there says how many the Align tab holds: the badge must
 * never lead to a list with nothing in it and nothing saying where it went. The
 * score threshold is on a proposal's scale, which V is not, so "Show weak
 * proposals" is not offered on that tab.
 *
 * **The list, the counts and the state they were asked for arrive together.**
 * Until the first answer settles, only the page heading and gated loading
 * indicator render, and a first-load failure renders no empty tabs or zero
 * counts beside it; once settled, switching filters keeps the last settled
 * inbox on screen via `usePage`'s `keepPrevious` until the next filter settles.
 *
 * **A kind with nothing open is absent from `counts`, not zero**, because
 * `counts` comes from a SQL `GROUP BY`. Answering the last proposal of the
 * selected kind would therefore take its tab out of the row *underneath the
 * person's own selection*: the list would go blank, no tab would read
 * pressed, the header would still say "N open", and nothing would say what
 * had happened or how to get back.
 *
 * **The selected kind keeps its tab, at zero, and the screen says so.** The
 * other defensible answer — fall back to `All` — was rejected deliberately:
 * it changes what is listed without the person touching a control, and it
 * throws away the one fact worth reporting, which is that they have just
 * cleared that kind out. Keeping the selection means the tab has to stay
 * drawn, or a filter would be in force with nothing on screen holding
 * `aria-pressed` — so `tabs` appends the selected kind when `counts` no
 * longer carries it. `EmptyState` then names the kind and points at the other
 * tabs, which hold whatever is left and are already on screen.
 */
import { type Ref, useContext, useEffect, useRef, useState } from 'react'
import { AlignSuggestions } from './AlignSuggestions.tsx'
import type { AlignList } from './alignSuggestions'
import { count } from './count'
import {
  INBOX_MIN_SCORE,
  type Inbox,
  inboxTotal,
  kindLabel,
  PROPOSAL_STATES,
  type ProposalState,
  retryProposalUpdate,
} from './curation'
import { EmptyState } from './EmptyState'
import { useGate } from './gate'
import {
  alignSuggestionsRead,
  INBOX_PREFIXES,
  proposalFilterOf,
  proposalsRead,
} from './pageReads'
import {
  loadPageImageSize,
  type PageImageSize,
  PageImageSizeContext,
  savePageImageSize,
} from './proposalPageSize'
import { ProposalRow } from './ProposalRow'
import { invalidate, readsUnder } from './reads'
import { askScanFeed, type Batch, onScanEnd } from './scanFeed'
import { PageLoading } from './settingsLayout'
import {
  type DecisionKind,
  ProposalProcessingContext,
  proposalReportKey,
  useDocumentPaint,
} from './shell'
import { messageOf } from './message'
import { useDocumentTitle } from './title'
import { usePage } from './usePage'

/** The kind `counts` carries the align suggestions under. */
const ALIGN = 'align'

export function Proposals() {
  useDocumentTitle('Proposals')
  if (useGate()?.who.admin === false) {
    return (
      <p role="alert">
        The proposals inbox is only available to administrators.
      </p>
    )
  }
  return <ProposalInbox />
}

function ProposalInbox() {
  const processing = useContext(ProposalProcessingContext)
  const reportRef = useRef<HTMLElement>(null)
  const [state, setState] = useState<ProposalState>('open')
  const [kind, setKind] = useState<string | undefined>(undefined)
  const [showWeak, setShowWeak] = useState(false)
  const [expanded, setExpanded] = useState<number | null>(null)
  const [libraryRevision, setLibraryRevision] = useState(0)
  const [chosenPageSize, setPageSize] =
    useState<PageImageSize>(loadPageImageSize)
  // The server draws the default, as the choice is kept in this browser. React
  // keeps an attribute the server drew, so the hydrating render draws it too.
  const pageSize = useDocumentPaint() ? 'small' : chosenPageSize

  const currentRead = proposalsRead({
    state,
    kind,
    min_score: showWeak ? 0 : INBOX_MIN_SCORE,
  })
  const {
    ready,
    answers: [inbox, align],
    failures: [inboxFailure, alignFailure],
    addresses,
    loadingDrawn,
  } = usePage<[Inbox, AlignList?]>(
    kind === ALIGN ? [currentRead, alignSuggestionsRead(state)] : [currentRead],
    { keepPrevious: true },
  )
  const readFailure = inboxFailure ?? alignFailure

  useEffect(() => onScanEnd(() => setLibraryRevision((r) => r + 1)), [])

  /** Ask the server the same question again — see this file's doc comment. */
  const reload = () => {
    void invalidate(currentRead, ...readsUnder(...INBOX_PREFIXES))
  }

  if (
    inbox !== undefined &&
    expanded !== null &&
    !inbox.proposals.some((p) => p.id === expanded)
  ) {
    setExpanded(null)
  }

  if (!ready) {
    return (
      <div className="proposals">
        <h1>Proposals</h1>
        <PageLoading drawn={loadingDrawn} />
      </div>
    )
  }

  const failure = readFailure === undefined ? undefined : messageOf(readFailure)
  const failureBanner = failure !== undefined && (
    <div className="failure">
      <p role="alert">{failure}</p>
      <button type="button" className="retry" onClick={reload}>
        Retry
      </button>
    </div>
  )

  if (inbox === undefined) {
    return (
      <div className="proposals">
        <h1>Proposals</h1>
        {failureBanner}
      </div>
    )
  }

  // What the list on screen answers — see this file's doc comment.
  const shownFilter = proposalFilterOf(addresses[0])
  const shown = shownFilter?.state ?? state
  const shownKind = shownFilter !== undefined ? shownFilter.kind : kind
  const shownWeak = shownFilter !== undefined ? shownFilter.showWeak : showWeak
  const proposals = inbox.proposals
  const counts = inbox.counts
  const total = inboxTotal(counts)
  const alignCount = counts[ALIGN] ?? 0

  // The selected kind keeps its tab even once its last proposal is answered
  // and the server stops reporting it — see this file's doc comment.
  const tabs: [string, number][] = Object.entries(counts)
  if (kind !== undefined && !(kind in counts)) {
    tabs.push([kind, 0])
  }
  const problem = processing?.problem
  const reportKey = problem == null ? undefined : proposalReportKey(problem)
  const retry =
    reportKey !== undefined && processing?.retryThrough === problem?.through
  const reportVisible =
    reportKey !== undefined &&
    (retry || reportKey !== processing?.dismissedReport)

  return (
    <div className="proposals" data-page-size={pageSize}>
      {/* O163: the visible heading is a count; its name also says which
          screen it heads. */}
      <h1>
        <span className="visually-hidden">Proposals, </span>
        {total} {shown}
      </h1>
      {failureBanner}
      {/* The three states, as C3 §4's "their own filters". A row of its own
          because a state and a kind are two filters, not two values of one —
          and pills rather than tabs because it is the coarser of the two
          (spec §12.3). */}
      <div className="proposal-states" role="group" aria-label="State">
        {PROPOSAL_STATES.map(({ state: s, label }) => (
          <button
            key={s}
            type="button"
            className="state"
            aria-pressed={state === s}
            onClick={() => setState(s)}
          >
            {label}
          </button>
        ))}
      </div>
      {/* One-of-N, so it wears the underlined tab look `config-nav` and the
          rule preview wear (§12.3). Named as a group, as the state row is, so
          a pressed button sits inside a filter that has a name (O156). */}
      <div className="proposal-tabs" role="group" aria-label="Kind">
        <button
          type="button"
          className="tab"
          aria-pressed={kind === undefined}
          onClick={() => setKind(undefined)}
        >
          All {total}
        </button>
        {tabs.map(([k, n]) => (
          <button
            key={k}
            type="button"
            className="tab"
            aria-pressed={kind === k}
            onClick={() => setKind(k)}
          >
            {kindLabel(k)} {n}
          </button>
        ))}
      </div>
      {/* **The label does not flip.** A label reading "Show weak proposals" or
          "Hide weak proposals" would say the same fact twice beside
          `aria-pressed`, disagreeing for as long as a click was in flight. A
          checkbox says its state with its box.

          It also takes a coupling out of `EmptyState`. That component names
          "Show weak proposals" in its copy, and the two would agree only
          because the branches happen to line up: `inbox-weak-hidden` and
          `decided-weak-hidden` are chosen on `!shownWeak` below, which is
          exactly when a flipping label would read "Show". An unconditional
          label stays true however those branches move later. */}
      <div className="checks weak-check">
        {shownKind === ALIGN ? (
          <p className="align-order">
            {alignCount > 0 &&
              `${shown === 'open' ? 'Best match first.' : 'Latest decision first.'} V is the share of pages that pair.`}
          </p>
        ) : (
          <label>
            <input
              type="checkbox"
              checked={showWeak}
              onChange={(e) => {
                setShowWeak(e.target.checked)
              }}
            />
            Show weak proposals
          </label>
        )}
        <button
          type="button"
          className="proposal-report-jump"
          disabled={!reportVisible}
          onClick={() => reportRef.current?.focus()}
        >
          View update report
        </button>
        {/* Every page image on this screen, both tabs' kinds alike, so one
            control for the page. Last in the row on every tab, so a narrow
            screen wraps it to a line of its own rather than the report
            button's kept slot; its label does not flip, for the reason
            above. */}
        <label>
          <input
            type="checkbox"
            checked={pageSize === 'large'}
            onChange={(e) => {
              const next = e.target.checked ? 'large' : 'small'
              setPageSize(next)
              savePageImageSize(next)
            }}
          />
          Show larger pages
        </label>
      </div>
      {shownKind === undefined && alignCount > 0 && (
        <div className="align-pointer">
          <p>
            {count(alignCount, 'align suggestion', 'align suggestions')}{' '}
            {alignCount === 1 ? 'is' : 'are'} {shown}.
          </p>
        </div>
      )}
      <PageImageSizeContext value={pageSize}>
        {shownKind === ALIGN ? (
          <AlignSuggestions
            suggestions={align?.suggestions ?? []}
            state={shown}
            libraryRevision={libraryRevision}
            onChanged={reload}
          />
        ) : proposals.length === 0 &&
          shownKind === undefined &&
          shownWeak &&
          alignCount > 0 ? null : proposals.length === 0 ? (
          <EmptyState
            kind={
              shown === 'open'
                ? shownKind !== undefined && total > 0
                  ? 'kind-answered'
                  : shownWeak
                    ? 'inbox-clear'
                    : 'inbox-weak-hidden'
                : shownKind !== undefined && total > 0
                  ? 'decided-kind-none'
                  : shownWeak
                    ? 'decided-none'
                    : 'decided-weak-hidden'
            }
            label={shownKind === undefined ? undefined : kindLabel(shownKind)}
            decided={shown === 'open' ? undefined : shown}
          />
        ) : (
          <ul className="proposal-list">
            {proposals.map((p) => (
              <ProposalRow
                key={p.id}
                proposal={p}
                expanded={expanded === p.id}
                libraryRevision={libraryRevision}
                onToggle={() => setExpanded((e) => (e === p.id ? null : p.id))}
                onChanged={reload}
              />
            ))}
          </ul>
        )}
      </PageImageSizeContext>
      {problem != null && reportKey !== undefined && reportVisible && (
        <ProposalProblem
          key={reportKey}
          ref={reportRef}
          batch={problem}
          kind={processing?.problemKind}
          retry={retry}
          dismiss={() => processing?.dismissReport(reportKey)}
        />
      )}
    </div>
  )
}

const REPORT_WORDS: Record<Batch['outcome'], string> = {
  updated: 'Library updated with warnings.',
  derive_failed: 'The rule was saved, but the library may be partly updated.',
  refresh_failed:
    'The store was updated, but the catalog could not be refreshed.',
}

/** Only a proposal's accept saves a rule, so other decisions are named as such. */
function reportWords(
  { first, through, outcome }: Batch,
  kind: DecisionKind | undefined,
): string {
  if (outcome !== 'derive_failed' || kind === 'proposal')
    return REPORT_WORDS[outcome]
  return `${first === through ? 'The decision was' : 'The decisions were'} saved, but the library may be partly updated.`
}

function ProposalProblem({
  batch,
  kind,
  retry,
  dismiss,
  ref,
}: {
  batch: Batch
  kind: DecisionKind | undefined
  retry: boolean
  dismiss: () => void
  ref: Ref<HTMLElement>
}) {
  const [retrying, setRetrying] = useState(false)
  const [failure, setFailure] = useState<string>()
  const retryUpdate = async () => {
    setRetrying(true)
    setFailure(undefined)
    try {
      await retryProposalUpdate(batch.through)
      await askScanFeed(true)
    } catch (error) {
      setFailure(messageOf(error))
    } finally {
      setRetrying(false)
    }
  }
  return (
    <section
      className="proposal-update-problem"
      aria-label="Proposal update report"
      tabIndex={-1}
      ref={ref}
    >
      <p>
        <strong>
          {batch.first === batch.through
            ? `Decision ${batch.through}`
            : `Decisions ${batch.first}–${batch.through}`}
        </strong>
        {' · '}
        {reportWords(batch, kind)}
      </p>
      {batch.messages.map((message) => (
        <p key={message}>{message}</p>
      ))}
      {retry ? (
        <button
          type="button"
          className="retry"
          onClick={retryUpdate}
          disabled={retrying}
        >
          {retrying ? 'Retrying…' : 'Retry'}
        </button>
      ) : (
        <button type="button" onClick={dismiss}>
          Dismiss report
        </button>
      )}
      {failure !== undefined && <p role="alert">{failure}</p>}
    </section>
  )
}
