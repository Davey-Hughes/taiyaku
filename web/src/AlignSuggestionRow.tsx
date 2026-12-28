/**
 * One align suggestion: the line naming its two volumes and its V, and the
 * evidence it opens (align suggestions spec §9). Accept moves files, so it
 * sits in the panel beside the preview of what would move; the other
 * decisions are one press on the line. The evidence is asked for when the row
 * opens, since its preview derives the whole library, and again when a library
 * update ends, as that can change what the accept would move. A reopened row
 * draws the answer it was given last while it asks again, so its pages are
 * there at once; only the new answer's preview can be accepted.
 */
import {
  type ReactNode,
  type RefObject,
  useEffect,
  useRef,
  useState,
} from 'react'
import { Link } from 'react-router'
import {
  type AlignBlocked,
  type AlignDetail,
  type AlignNamed,
  type AlignPreview,
  type AlignSide,
  type AlignSuggestion,
  acceptAlignSuggestion,
  acceptedTitle,
  alignSuggestionDetail,
  cannotApply,
  directoryOf,
  dismissAlignSuggestion,
  followingMoves,
  matchesFileAlone,
  type NoSeries,
  placedIn,
  previewSentence,
  reopenAlignSuggestion,
  sideTitle,
  strandedSentence,
  unacceptAlignSuggestion,
  undoneTitle,
  waysOut,
} from './alignSuggestions'
import { copyAssetVersion } from './assetVersion'
import { statusOf } from './config'
import { copyPage } from './copies'
import { count } from './count'
import { editionKindLabel, type ProposalState } from './curation'
import { useGate } from './gate'
import { HeldButton } from './HeldButton'
import { useFocusLeavesHeld } from './hooks'
import { messageOf, sentenceOf } from './message'
import { usePageImageSize } from './proposalPageSize'
import { askRuleEditor, type RuleAsk } from './ruleAsk'
import type { Rule } from './rules'
import { useRecordAcceptance } from './shell'
import { volumeTag } from './workCuration'

/**
 * The long edge asked of a paired page at each size the Proposals page draws
 * (`proposalPageSize.ts`). A page is drawn up to about 17rem tall, or 33rem
 * when larger, so each holds it sharp on a 2x screen.
 */
const PAIRED_PAGE_EDGE = { small: 600, large: 1200 } as const

/**
 * How long an open row waits to ask again while another derive runs, doubled
 * each time up to the second: a preview of another row takes a moment, but a
 * library job can hold the lease for minutes.
 */
const BUSY_RETRY_MS = 1000
const BUSY_RETRY_MAX_MS = 16_000

/** Why the row's evidence could not be read. */
interface Failure {
  words: string
  /** No such suggestion is on any list now, so asking again cannot help. */
  gone: boolean
}

/** The row's evidence, with what it was asked under. */
interface EvidenceAnswer {
  detail: AlignDetail
  /** The opening of the row that asked for it. */
  opening: number
  libraryRevision: number
  state: ProposalState
}

/** A side on the collapsed line, whose title gives way before its volume. */
function LineSide({ side }: { side: AlignSide }) {
  return (
    <span className="align-side">
      <span className="align-title">{side.series}</span>{' '}
      <span className="align-tag">
        {side.volume !== null &&
          `${volumeTag(side.volume, side.volume_end)} · `}
        {side.key}
      </span>
    </span>
  )
}

/** One page of a pair, opening whole in a tab of its own beside the evidence. */
function PairedPage({ side, page }: { side: AlignSide; page: number }) {
  const edge = PAIRED_PAGE_EDGE[usePageImageSize()]
  const versions = useGate()?.who.asset_versions
  const version = copyAssetVersion(
    side.sha256,
    page,
    versions?.page,
    side.path,
    versions?.render_tags,
  )
  return (
    <a
      href={copyPage(side.sha256, page, undefined, version)}
      target="_blank"
      rel="noreferrer"
    >
      <img
        src={copyPage(side.sha256, page, edge, version)}
        alt={`${sideTitle(side)} page ${page + 1}`}
        loading="lazy"
      />
    </a>
  )
}

function SideFacts({ side }: { side: AlignSide }) {
  return (
    <div className="side">
      <h2 className="side-title">{sideTitle(side)}</h2>
      <p className="directories">
        <code>{side.path}</code>
      </p>
      <dl className="facts">
        <div className="fact">
          <dt>pages</dt>
          <dd>{side.pages}</dd>
        </div>
        <div className="fact">
          <dt>edition</dt>
          <dd>
            {side.kind === null
              ? side.key
              : `${side.key} · ${editionKindLabel(side.kind)}`}
          </dd>
        </div>
      </dl>
    </div>
  )
}

/**
 * A volume a refusal names, linked to its page, where its files are picked. A
 * file the library no longer holds is in no volume, so it has no page.
 */
function VolumeLink({ named }: { named: AlignNamed }) {
  if (named.slug === '') return <>a volume the library no longer holds</>
  return (
    <Link to={`/works/${encodeURIComponent(named.slug)}`}>
      {sideTitle(named)}
    </Link>
  )
}

/** Where a refusal's file sits. */
function FilePath({ named }: { named: AlignNamed }) {
  if (named.path === '') return <>a file the library no longer holds</>
  return <code>{named.path}</code>
}

/**
 * A link opening the rule editor with `ask`. The ask is held in this tab, so
 * a press that opens the link in another leaves it out: the editor there could
 * not take it, and this tab's next visit to Rules would.
 */
function RuleLink({
  ask,
  boxed = false,
  children,
}: {
  ask: RuleAsk
  /** Drawn as a button, for a link that opens a new rule. */
  boxed?: boolean
  children: ReactNode
}) {
  return (
    <Link
      className={boxed ? 'make-rule' : undefined}
      to="/config/rules"
      onClick={(e) => {
        if (e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) return
        askRuleEditor(ask)
      }}
    >
      {children}
    </Link>
  )
}

/** A link opening the rule editor with `draft` filled in, unsaved. */
function MakeRule({ draft }: { draft: Partial<Rule> }) {
  return (
    <RuleLink boxed ask={{ draft }}>
      Make a rule…
    </RuleLink>
  )
}

/** What an admin can still do where a rule on the directory reaches too far. */
const BY_HAND =
  '; a rule for this file alone can be written by hand, and its preview shows what it would move'

/**
 * Why no rule would make the moving file another copy of the holder's.
 * `fileAlone` says the rule asked about already matches that file alone.
 */
function noSeriesWords(
  why: NoSeries | null,
  moving: AlignNamed,
  fileAlone: boolean,
): ReactNode {
  switch (why) {
    case 'volume':
      return 'the two files’ names give different volumes, and a rule sets none'
    case 'hand':
      return (
        <>
          an admin's hand value holds <VolumeLink named={moving} /> where it is
        </>
      )
    case 'moving':
      return (
        <>
          the rule would take a file out of <VolumeLink named={moving} /> that a
          join put there, or part it from another file there
        </>
      )
    case 'others':
      return (
        <>
          the rule would also move other files under{' '}
          <code>{directoryOf(moving.path)}</code>, and would part one from a
          file in its volume, or undo a join or a hand value
          {BY_HAND}
        </>
      )
    case 'unmatched':
      return `the rule would also take a file it does not match out of the volume it is in${fileAlone ? '' : BY_HAND}`
    case 'waiting':
      return 'a new or changed file has still to be read, so what the rule would move is not known yet'
    default:
      return 'the file holding the key has a name that gives another series or volume than the one it is in, so no series would put another beside it'
  }
}

/** The hand values on a work, in the words its page gives them. */
function handWords({
  series,
  volume,
  title,
}: Extract<AlignBlocked, { kind: 'held-by-hand' }>['hand']): string {
  const words = [
    series === null ? undefined : `series ${series}`,
    volume === null ? undefined : `volume ${volume}`,
    title === null ? undefined : `title ${title}`,
  ].filter((word) => word !== undefined)
  return words.length === 0 ? 'a value set by hand' : words.join(', ')
}

/**
 * What the join step found in the accept's way, each file linked to its
 * volume. A taken key is the one refusal a rule on one directory or file can
 * clear, so only it offers ways out, each only where its rule does what its
 * line says; the others name what holds the files and where to change it.
 * `sameDirectory` counts the other rows the list refused for a file in this
 * one's directory: a fact of that list, not a promise of what a rule would
 * clear.
 */
function BlockedBy({
  id,
  blocked,
  sameDirectory,
}: {
  id: number
  blocked: AlignBlocked
  sameDirectory: number
}) {
  switch (blocked.kind) {
    case 'key-taken': {
      const { key, holder, moving, pattern, no_series } = blocked
      const { suggested_key, ends_split } = blocked
      const rules = waysOut(id, blocked)
      const directory = directoryOf(moving.path)
      const fileAlone = pattern !== null && matchesFileAlone(pattern)
      const place = <code>{fileAlone ? moving.path : directory}</code>
      return (
        <div className="blocked-by">
          <p>
            <VolumeLink named={holder} /> already has a {key} edition:{' '}
            <FilePath named={holder} />. <VolumeLink named={moving} /> would be
            a second.
          </p>
          <ol className="ways-out" aria-label="Ways out">
            <li>
              {rules.ownKey === undefined ? (
                <span>
                  A different edition: no rule is offered, as none matches this
                  edition's files and no others.
                </span>
              ) : (
                <>
                  <span>
                    A different edition: give {place} an edition key of its own,{' '}
                    <code>{suggested_key}</code>.
                    {ends_split !== null &&
                      ` This rule makes the runs of ${ends_split} one series again.`}
                    {fileAlone &&
                      ' If the file is renamed and the rule is not, the volume can show it as two editions, and this pair is on no list.'}
                  </span>
                  <MakeRule draft={rules.ownKey} />
                </>
              )}
            </li>
            <li>
              {rules.sameEdition !== undefined ? (
                <>
                  <span>
                    Another copy of the same edition: give {place} the series{' '}
                    {holder.series}.
                  </span>
                  <MakeRule draft={rules.sameEdition} />
                </>
              ) : (
                <span>
                  Another copy of the same edition: no rule is offered, as{' '}
                  {rules.ownKey === undefined
                    ? "none matches this edition's files and no others"
                    : noSeriesWords(no_series, moving, fileAlone)}
                  .
                </span>
              )}
            </li>
            <li>
              <span>Neither: Dismiss this suggestion.</span>
            </li>
          </ol>
          {fileAlone && (
            <p className="file-alone">
              A rule here matches that file alone, as one on its directory could
              cover other editions. It stops applying if the file is renamed, so
              change the rule with the name.
            </p>
          )}
          {sameDirectory > 0 && (
            <p className="same-directory">
              {count(sameDirectory, 'other open row is', 'other open rows are')}{' '}
              refused for a file in <code>{directory}</code>.
            </p>
          )}
        </div>
      )
    }
    case 'held-by-rule': {
      const { file, rule } = blocked
      return (
        <div className="blocked-by">
          <p>
            A rule holds <FilePath named={file} /> in the series {file.series}
            {rule === null ? (
              '.'
            ) : (
              <>
                : {rule.kind} <code>{rule.pattern}</code>.{' '}
                <RuleLink ask={{ open: rule.id }}>Open the rule</RuleLink>
              </>
            )}
          </p>
        </div>
      )
    }
    case 'held-by-hand': {
      const { file, hand } = blocked
      return (
        <div className="blocked-by">
          <p>
            <VolumeLink named={file} /> is held where it is by an admin's hand
            value: {handWords(hand)}.
          </p>
        </div>
      )
    }
    case 'split': {
      const [one, two] = blocked.files
      return (
        <div className="blocked-by">
          <p>
            An admin split <VolumeLink named={one} /> (<FilePath named={one} />)
            from <VolumeLink named={two} /> (<FilePath named={two} />
            ).
          </p>
        </div>
      )
    }
    case 'part-of-a-copy': {
      const { part, copy } = blocked
      return (
        <div className="blocked-by">
          <p>
            <FilePath named={part} /> is one file of a copy in several, in{' '}
            <VolumeLink named={part} />, which joins only whole:
          </p>
          <ul>
            {copy.map((file) => (
              <li key={file.sha256}>
                <FilePath named={file} />
              </li>
            ))}
          </ul>
        </div>
      )
    }
  }
}

/**
 * Whether `err` is the server saying the write does not fit how things stand:
 * the pair was decided or split since (409), or no such pair is left (404).
 */
const isRefusal = (err: unknown): boolean => {
  const status = statusOf(messageOf(err))
  return status === 409 || status === 404
}

function AcceptPanel({
  suggestion,
  preview,
  checked,
  sameDirectory,
  line,
  onAccepted,
  onRefused,
}: {
  suggestion: AlignSuggestion
  preview: AlignPreview
  /** Whether `preview` answers this opening of the row under this library. */
  checked: boolean
  sameDirectory: number
  /** The row's own button, which takes the focus Accept cannot keep. */
  line: RefObject<HTMLButtonElement | null>
  onAccepted: () => void
  /** The server refused it as things stand, saying why. */
  onRefused: (why: string) => void
}) {
  const [submission, setSubmission] = useState<
    'idle' | 'accepting' | 'accepted'
  >('idle')
  const [failure, setFailure] = useState<string>()
  const recordAcceptance = useRecordAcceptance()
  const following = followingMoves(suggestion, preview)
  const stranded = strandedSentence(preview)
  const button = useRef<HTMLButtonElement>(null)
  const nothingMoves = preview.moves.length === 0
  useFocusLeavesHeld(nothingMoves, button, line)

  const accept = () => {
    setSubmission('accepting')
    setFailure(undefined)
    acceptAlignSuggestion(suggestion.id).then(
      ({ sequence }) => {
        // Not enabled again: the list still draws this row until its reload
        // lands, and a second press would be refused as already decided.
        setSubmission('accepted')
        recordAcceptance(
          sequence,
          acceptedTitle(suggestion, preview),
          'suggestion',
        )
        onAccepted()
      },
      (err: unknown) => {
        setSubmission('idle')
        setFailure(sentenceOf(err))
        if (isRefusal(err)) onRefused(sentenceOf(err))
      },
    )
  }

  // A preview kept from an earlier opening stays drawn while it is asked for
  // again, as it is the same unless the library changed, which drops it; the
  // button says it is being checked rather than the sentence moving. It is
  // held for that wait and not `disabled`, as the end of a library update,
  // which an accept queues, starts one on whichever row has the focus by then.
  return (
    <div className="align-accept" aria-busy={!checked}>
      <p className="consequence">{previewSentence(suggestion, preview)}</p>
      {following.length > 0 && (
        <ul className="align-following">
          {following.map(({ path, after }) => (
            <li key={path}>
              <code>{path}</code> to {placedIn(suggestion, after)} ·{' '}
              {after.edition}
            </li>
          ))}
        </ul>
      )}
      {stranded !== undefined && <p className="the-fold">{stranded}</p>}
      {preview.blocked_by !== undefined && (
        <BlockedBy
          id={suggestion.id}
          blocked={preview.blocked_by}
          sameDirectory={sameDirectory}
        />
      )}
      <HeldButton
        ref={button}
        type="button"
        className="accept"
        disabled={nothingMoves}
        held={!checked || submission !== 'idle'}
        onClick={accept}
      >
        {submission === 'accepting'
          ? 'Accepting…'
          : checked
            ? 'Accept'
            : 'Checking…'}
      </HeldButton>
      {failure !== undefined && (
        <p className="accept-failure" role="alert">
          {failure}
        </p>
      )}
    </div>
  )
}

/**
 * What stands where the preview would: why the evidence could not be read and
 * a way to ask again, or, with no `failure`, that the list no longer holds
 * this pair as it stands, whichever way it changed, and a way to read it again.
 */
function AskAgain({
  failure,
  again,
  onRetry,
  onReload,
}: {
  failure: string | undefined
  /** The button, which goes with the answer it asks for. */
  again: RefObject<HTMLButtonElement | null>
  onRetry: () => void
  onReload: () => void
}) {
  const outOfDate = failure === undefined
  return (
    <div className="align-unread">
      {outOfDate ? (
        <p role="status">
          This suggestion has changed since this list was read, so there is
          nothing to answer here.
        </p>
      ) : (
        <p className="evidence-failure" role="alert">
          {failure}
        </p>
      )}
      <button
        ref={again}
        type="button"
        className="retry"
        onClick={outOfDate ? onReload : onRetry}
      >
        {outOfDate ? 'Reload the list' : 'Try again'}
      </button>
    </div>
  )
}

/** The pages that pair and the two files, with `children` under them. */
function Evidence({
  detail: { suggestion, pages },
  children,
}: {
  detail: AlignDetail
  children: ReactNode
}) {
  const { a, b, long_paired } = suggestion
  return (
    <>
      <ul className="page-pairs" aria-label="Pages that pair">
        {pages.map(([ofA, ofB]) => (
          <li key={`${ofA}-${ofB}`}>
            <PairedPage side={a} page={ofA} />
            <PairedPage side={b} page={ofB} />
            <span className="page-pair-numbers">
              page {ofA + 1} ⇄ {ofB + 1}
            </span>
          </li>
        ))}
      </ul>
      <p className="paired-share">
        {long_paired} of {Math.max(a.slots, b.slots)} pages pair in runs of 4 or
        more, counting a double page as two.
      </p>
      <div className="sides">
        <SideFacts side={a} />
        <SideFacts side={b} />
      </div>
      {children}
    </>
  )
}

export function AlignSuggestionRow({
  suggestion,
  state,
  expanded,
  libraryRevision = 0,
  sameDirectory = 0,
  onToggle,
  onChanged,
  onRefused = () => {},
}: {
  suggestion: AlignSuggestion
  state: ProposalState
  expanded: boolean
  libraryRevision?: number
  /**
   * How many other rows of the list an accept cannot apply for a file in the
   * directory this one's refusal names.
   */
  sameDirectory?: number
  onToggle: () => void
  /** A write moved both the list and its counts: ask the server again. */
  onChanged: () => void
  /**
   * The server refused a write for how things stand, in `why`'s words: the
   * list may be out of date, and this row may go with its next answer.
   */
  onRefused?: (why: string) => void
}) {
  const { id, v, a, b, in_effect } = suggestion
  // Only Open's answer carries it, and only an open pair has an accept.
  const refused = state === 'open' ? cannotApply(suggestion) : undefined
  const [lastAnswer, setLastAnswer] = useState<EvidenceAnswer>()
  // Moved as the row opens, not after: the render that reopens it already
  // knows its kept answer is an earlier opening's, so Accept is never live on
  // it, not even for the frame before an effect could run.
  const [opening, setOpening] = useState(0)
  const [wasExpanded, setWasExpanded] = useState(expanded)
  if (expanded !== wasExpanded) {
    setWasExpanded(expanded)
    if (expanded) setOpening((n) => n + 1)
  }
  const [failure, setFailure] = useState<Failure>()
  const [attempt, setAttempt] = useState(0)
  const [writeFailure, setWriteFailure] = useState<string>()
  const [writing, setWriting] = useState(false)
  // `disabled` waits for a render, and two presses in one frame do not.
  const inFlight = useRef(false)
  const recordAcceptance = useRecordAcceptance()

  // biome-ignore lint/correctness/useExhaustiveDependencies: `attempt` is a trigger: it asks the same question again.
  useEffect(() => {
    if (!expanded) {
      setFailure(undefined)
      return
    }
    let cancelled = false
    let retry: number | undefined
    let wait = BUSY_RETRY_MS
    const asked = { opening, libraryRevision, state }
    // The server previews one suggestion at a time, so a row opened while
    // another is still being previewed is refused for a moment. That one
    // refusal is not shown; a library job, which takes longer, is.
    const ask = (refused: boolean) => {
      alignSuggestionDetail(id).then(
        (next) => {
          if (cancelled) return
          setLastAnswer({ detail: next, ...asked })
          setFailure(undefined)
        },
        (err: unknown) => {
          if (cancelled) return
          const status = statusOf(messageOf(err))
          const busy = status === 409
          if (!busy || refused)
            setFailure({ words: sentenceOf(err), gone: status === 404 })
          if (busy) {
            retry = window.setTimeout(askWhenShown, wait)
            wait = Math.min(wait * 2, BUSY_RETRY_MAX_MS)
          }
        },
      )
    }
    // Nobody reads a hidden page, and each ask can derive the whole library.
    const askWhenShown = () => {
      if (document.hidden)
        document.addEventListener('visibilitychange', askWhenShown, {
          once: true,
        })
      else ask(true)
    }
    ask(false)
    return () => {
      cancelled = true
      window.clearTimeout(retry)
      document.removeEventListener('visibilitychange', askWhenShown)
    }
  }, [expanded, id, opening, libraryRevision, state, attempt])

  // An answer from before a library update, or for another state's list, may
  // name files that have since moved, so a reopen does not draw it. An open
  // row keeps drawing its own while it asks again.
  const kept =
    lastAnswer !== undefined &&
    lastAnswer.state === state &&
    (lastAnswer.opening === opening ||
      lastAnswer.libraryRevision === libraryRevision)
      ? lastAnswer
      : undefined
  // An answer kept past a collapse or a library update would offer Accept on
  // an old preview.
  const checked =
    kept !== undefined &&
    kept.opening === opening &&
    kept.libraryRevision === libraryRevision
  const retry = () => setAttempt((n) => n + 1)
  // Only an open pair has a preview, and each decision has its own time, so
  // either says the pair is not as this list has it, whoever changed it.
  const outOfDate =
    failure?.gone === true ||
    (kept !== undefined &&
      ((kept.detail.preview !== null) !== (state === 'open') ||
        kept.detail.suggestion.decided_at !== suggestion.decided_at))
  const line = useRef<HTMLButtonElement>(null)
  const again = useRef<HTMLButtonElement>(null)
  useFocusLeavesHeld(failure === undefined && !outOfDate, again, line)
  const askAgain = (failure !== undefined || outOfDate) && (
    <AskAgain
      failure={outOfDate ? undefined : failure?.words}
      again={again}
      onRetry={retry}
      onReload={() => {
        // The list can hold the pair again by now, and then this row stays.
        retry()
        onChanged()
      }}
    />
  )

  const answer = (write: () => Promise<unknown>) => {
    if (inFlight.current) return
    inFlight.current = true
    setWriting(true)
    setWriteFailure(undefined)
    write()
      .then(onChanged, (err: unknown) => {
        setWriteFailure(sentenceOf(err))
        if (isRefusal(err)) onRefused(sentenceOf(err))
      })
      .finally(() => {
        inFlight.current = false
        setWriting(false)
      })
  }

  return (
    <li>
      <div className="row">
        <button
          ref={line}
          type="button"
          className="disclosure align-line"
          aria-expanded={expanded}
          onClick={onToggle}
        >
          <LineSide side={a} /> <span>⇄</span> <LineSide side={b} />{' '}
          <span className="align-facts">
            <span className="score">V {v.toFixed(2)}</span>
            {state === 'accepted' && (
              <>
                {' '}
                <span className="effect">
                  {in_effect ? 'in effect' : 'not in effect'}
                </span>
              </>
            )}
          </span>
          {refused !== undefined && (
            <>
              {' '}
              <span className="cannot-apply">{refused}</span>
            </>
          )}
        </button>
        {state === 'open' && (
          <HeldButton
            type="button"
            className="dismiss"
            held={writing}
            onClick={() => answer(() => dismissAlignSuggestion(id))}
          >
            Dismiss
          </HeldButton>
        )}
        {state === 'accepted' && (
          <HeldButton
            type="button"
            className="reopen"
            held={writing}
            onClick={() =>
              answer(async () => {
                const { sequence } = await unacceptAlignSuggestion(id)
                recordAcceptance(sequence, undoneTitle(suggestion), 'undo')
              })
            }
          >
            Undo accept
          </HeldButton>
        )}
        {state === 'dismissed' && (
          <HeldButton
            type="button"
            className="reopen"
            held={writing}
            onClick={() => answer(() => reopenAlignSuggestion(id))}
          >
            Reopen
          </HeldButton>
        )}
      </div>
      {writeFailure !== undefined && (
        <p className="write-failure" role="alert">
          {writeFailure}
        </p>
      )}
      {expanded && (
        <div className="proposal-detail">
          {kept !== undefined ? (
            <Evidence detail={kept.detail}>
              {askAgain ||
                (kept.detail.preview !== null && (
                  <AcceptPanel
                    suggestion={kept.detail.suggestion}
                    preview={kept.detail.preview}
                    checked={checked}
                    sameDirectory={sameDirectory}
                    line={line}
                    onAccepted={onChanged}
                    onRefused={onRefused}
                  />
                ))}
            </Evidence>
          ) : (
            askAgain || (
              <p className="loading" role="status">
                Reading the evidence…
              </p>
            )
          )}
        </div>
      )}
    </li>
  )
}
