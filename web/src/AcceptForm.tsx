/**
 * Accept, as a form — spec C3 §3 and §7.
 *
 * **Accepting writes a rule and queues derivation.** Derivation has exactly one
 * input — `scan_entry` swept through the rule set — so a direct write to
 * `series` or `edition` would be a second one, and the next `derive` would
 * decide the same material again without it. What this control produces is
 * therefore a `Rule`, and the route's contract is *the client shows the rule,
 * the server writes what it was shown*: `curation.ts`'s `Rule` round-trips
 * for that reason, and this form edits the offered one rather than deriving a
 * second.
 *
 * **A form and not a button, because the answer leaves fields undecided.**
 * "Yes, `Full Color Edition` is an edition of Go-Toubun" says nothing about
 * what that edition should be *called*, what kind of edition it is, or what
 * language it is in. `offered_rule` guesses the first two
 * from the suffix that made the proposal and never guesses the third; each is
 * offered here so a person can correct it before it is written.
 *
 * **And the pattern is editable because widening it is what the screen is
 * for.** The offered rule names one directory. C3 §3 chose a scannable inbox
 * over a triage loop so that a room full of proposals asking the same
 * question can be answered once — which is a widened pattern, and a widened
 * pattern is only safe to offer if what it would do is visible before it is
 * written. Every edit re-asks `POST /{id}/resolution`, and its answer is the
 * sentence over the button.
 *
 * **Widening needs `kind` as well as `pattern`, which is why there is a
 * control for it.** `rules::RuleKind` reads `prefix` as a literal `rel_path`
 * prefix, so a regex typed into a rule still marked `prefix` is compared as
 * its own source text and matches nothing — the form would answer "This rule
 * matches nothing" for a pattern that is exactly right. The two are edited
 * together.
 *
 * **The pattern, how it is read, and the three fields an accept decides are
 * what this form edits.** `root_id`, `match_on`, `set_series` and `note` are
 * sent back exactly as they arrived. `root_id` is the one worth naming:
 * `common_directory_pattern` scopes the offered rule to the single root its
 * subject sits under, and nothing here unscopes it, so a pattern widened in
 * this form is widened within that root. That is a limit on what the widest
 * pattern anybody types can reach and it is invisible in the pattern itself,
 * so the form says it under the box, where the widening happens.
 *
 * Unscoping is deliberately not one of the things this form offers, and the
 * reason is that it is the one widening the preview above the button could not
 * keep honest. The sweep scopes to `root_id` exactly as the write will, so
 * every other edit here is measured against what accepting it would do — but
 * `proposals.rs`'s I6 records that a NULL `root_id` means "every root,
 * forever", including a root nobody has added yet, and no sweep of the library
 * as it stands today can show that. `accept_with` takes a NULL one, so this is
 * a choice about what a screen should default anybody into rather than a
 * limitation: the store reserves it for "whoever deliberately widens a rule to
 * every root", and a text box on a triage form is not that.
 *
 * **Debounced, because `/resolution` sweeps the library.** That route
 * compiles every rule, reads every root and resolves every `scan_entry` row
 * through the same engine `derive` uses. It is on `spawn_blocking` and is
 * still the heaviest route in the API, and this form calls it while a pattern
 * is being typed; `debounce.ts` collapses a burst into the one call still
 * standing after the typing stops.
 *
 * **Accept is disabled whenever `refusals` returns anything** — every
 * condition `Resolution` carries, rather than the collateral one alone.
 * `accept_with` refuses on each of them with a 409, so a form mirroring fewer
 * offers a button that fails; and a guard drawn as a warning beside a live
 * button reads as a suggestion rather than as a refusal.
 *
 * **The answer must match both the edited rule and the library revision.**
 * Each edit or observed library change hides the old answer in the render
 * that shows the new inputs. A sequence number keeps a late sweep from
 * replacing a newer answer. Without both guards, widening while a sweep is
 * out could show the narrow rule's counts with Accept live, or a scan could
 * leave Accept live on a count it has already changed.
 *
 * **That guard covers a stale `Resolution` and nothing else — in particular
 * not a stale `rule`, which is a different failure and is not fixed here.**
 * The five controls seed from `rule` with `useState`, which runs once per
 * mount, and `candidate` spreads the *current* `rule` prop over them — so an
 * instance mounted against one offered rule and re-rendered against another
 * sends a splice: `pattern`, `kind` and the three `set_*` fields from the
 * rule it mounted with, `root_id`, `match_on`, `set_series` and `note` from
 * the one it is now being handed. Nothing in this file can see that; the fix
 * is that `ProposalRow` clears `detail` when the row collapses, so the form
 * is unmounted rather than kept across two different answers. This paragraph
 * is here so that the guarantee is not re-read out of the one above it.
 *
 * **And the reason it is disabled is attached to it, not merely near it.**
 * Whichever of the four states the form is in — still sweeping, refused,
 * broken, or clear — that message is what Accept is `aria-describedby`, so a
 * screen reader reading the control reads why it cannot be pressed rather than
 * finding an unexplained dead button. The block holding it is also a polite
 * live region, and it has to be one *statically*: the four states are separate
 * elements that replace each other, so a region declared on the message itself
 * would be created at the moment its own content appeared and announce
 * nothing. This is the higher-stakes half of the same thing the two failure
 * paragraphs already do with `role="alert"`.
 *
 * **A refused accept is still surfaced in the server's own words.** `api.ts`'s
 * `sendJson` carries a failed response's body into the error it throws, and
 * the 409 body names the series the accept would have moved. Reducing that to
 * a status would throw away the only part of it a person can act on.
 */
import {
  type FormEvent,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
} from 'react'
import {
  acceptProposal,
  consequence,
  editionKindLabel,
  THE_FOLD,
  type Resolution,
  refusals,
  resolution,
  type Rule,
  type Side,
} from './curation'
import { debounce } from './debounce'
import { messageOf } from './message'
import { ACCEPTED_PROPOSALS, RULES } from './pageReads'
import { invalidate } from './reads'
import { useRecordAcceptance } from './shell'

/**
 * The two `rules::RuleKind` values a rule written from a proposal can take.
 *
 * The enum also holds the builtin kinds, which take no pattern: two read a
 * number out of a filename, `builtin-series` reads a series from the root's
 * shape, `builtin-titletree` reads Titletree's directory layout from the path,
 * and `builtin-issue` reads comic issues. None answers "this directory is that
 * series".
 */
const MATCH_KINDS = ['prefix', 'regex']

/** `edition.kind` (`001_initial.sql`), with the empty string for its NULL. */
const EDITION_KINDS = ['', 'raw', 'official', 'fan']

/**
 * `options`, with `current` appended when it holds no such value.
 *
 * A `<select>` whose `value` matches none of its `<option>`s shows the first
 * option instead, and the next edit to any *other* field then submits that
 * substitute — the rule silently rewritten by the control drawn to display
 * it. Appending keeps whatever arrived both visible and selected.
 */
const including = (options: string[], current: string): string[] =>
  options.includes(current) ? options : [...options, current]

/** A text box says "unset" with `''`; a nullable `set_*` column says it with null. */
const orNull = (value: string): string | null => (value === '' ? null : value)

/** How long the typing has to stop for before the library is swept. */
const RESOLUTION_DEBOUNCE_MS = 250

const ROOT_SCOPE =
  'However wide this is made, it is matched under one root only — the one the subject sits under.'

export function AcceptFormPlaceholder() {
  return (
    <div className="accept-form">
      <div className="lab placeholder-line" />
      <div className="rule-fields">
        <div className="field pattern">
          <span className="placeholder-line" />
          <span className="placeholder-control" />
        </div>
        <p className="scope placeholder-text">{ROOT_SCOPE}</p>
        {['match', 'key', 'kind', 'language'].map((field) => (
          <div key={field} className="field">
            <span className="placeholder-line" />
            <span className="placeholder-control" />
          </div>
        ))}
      </div>
      <div className="why">
        <div className="preview-answer placeholder-line" />
        {/* The actual copy reserves its wrapped height at any text size. */}
        <p className="the-fold placeholder-text">{THE_FOLD}</p>
      </div>
      <span className="accept placeholder-text">Accept</span>
    </div>
  )
}

type PreviewRequest = { candidate: Rule; libraryRevision: number }
type PreviewAnswer = { request: PreviewRequest } & (
  | { preview: Resolution; failure?: never }
  | { preview?: never; failure: string }
)

export function AcceptForm({
  id,
  rule,
  target,
  libraryRevision = 0,
  onAccepted,
}: {
  id: number
  rule: Rule
  target: Side
  libraryRevision?: number
  /** The rule was written — the list and its counts both moved. */
  onAccepted: () => void
}) {
  const [pattern, setPattern] = useState(rule.pattern)
  const [matchKind, setMatchKind] = useState(rule.kind)
  const [editionKey, setEditionKey] = useState(rule.set_edition_key ?? '')
  const [editionKind, setEditionKind] = useState(rule.set_kind ?? '')
  const [language, setLanguage] = useState(rule.set_language ?? '')

  const [answer, setAnswer] = useState<PreviewAnswer>()
  const [failure, setFailure] = useState<string>()
  const [submission, setSubmission] = useState<
    'idle' | 'accepting' | 'accepted'
  >('idle')
  const latest = useRef(0)
  const whyId = useId()
  const recordAcceptance = useRecordAcceptance()

  /**
   * The rule as edited. Spread from the one the server offered, so every
   * field with no control above it goes back unchanged.
   */
  const candidate = useMemo<Rule>(
    () => ({
      ...rule,
      kind: matchKind,
      pattern,
      set_edition_key: orNull(editionKey),
      set_kind: orNull(editionKind),
      set_language: orNull(language),
    }),
    [rule, matchKind, pattern, editionKey, editionKind, language],
  )
  const request = useMemo<PreviewRequest>(
    () => ({ candidate, libraryRevision }),
    [candidate, libraryRevision],
  )

  /**
   * One debounced sweep for the life of the component — a fresh one per
   * render would have nothing pending to collapse into.
   *
   * The request is an argument so the sweep that survives the debounce
   * measures the rule that was standing when the typing stopped.
   */
  const ask = useMemo(
    () =>
      debounce((request: PreviewRequest, seq: number) => {
        resolution(id, request.candidate)
          .then((next) => {
            if (seq !== latest.current) return
            setAnswer({ request, preview: next })
          })
          .catch((err: unknown) => {
            if (seq !== latest.current) return
            setAnswer({ request, failure: messageOf(err) })
          })
      }, RESOLUTION_DEBOUNCE_MS),
    [id],
  )

  useEffect(() => {
    ask(request, latest.current)
    return () => {
      latest.current += 1
      ask.cancel()
    }
  }, [ask, request])

  const current = answer?.request === request ? answer : undefined
  const preview = current?.preview
  const previewFailure = current?.failure
  const reasons = preview === undefined ? [] : refusals(preview)

  const submit = (event: FormEvent) => {
    event.preventDefault()
    setSubmission('accepting')
    setFailure(undefined)
    acceptProposal(id, candidate).then(
      ({ sequence }) => {
        // The accept wrote a rule and moved this proposal to accepted, so
        // the rules and the accepted proposals Rules draws are out of date.
        void invalidate(RULES, ACCEPTED_PROPOSALS)
        // The scan feed refreshes Library views when derivation finishes.
        // **Deliberately not re-enabled here.** `onAccepted` is `Proposals`'
        // `reload`, which returns as soon as it has bumped a counter — the
        // list it re-asks for is still in flight when this handler returns,
        // and this row stays on screen for the whole of that round trip.
        // Setting the submission back to idle here, before that call
        // or after it, puts a live Accept back under the pointer for a
        // proposal the server has already moved to `accepted`; the second
        // POST comes back 409 and `sendJson` renders it as a red
        // `role="alert"` immediately after a successful accept, on the one
        // destructive control this screen has.
        //
        // What clears this state is the unmount: the reload lands without
        // this proposal in it, the row goes, and the form goes with it. If
        // the reload *fails* instead, the list keeps its own banner and its
        // Retry and this button stays dead — which is right, because the
        // accept it would repeat has already happened.
        setSubmission('accepted')
        recordAcceptance(sequence, target.title)
        onAccepted()
      },
      (err: unknown) => {
        // The failure path does re-enable, and has to: nothing was written,
        // the row is not going anywhere, and a second attempt is the only
        // thing left to do.
        setSubmission('idle')
        setFailure(messageOf(err))
      },
    )
  }

  return (
    <form className="accept-form" onSubmit={submit}>
      {/* O182: the `aria-label` repeats the heading's words because `.lab`
          draws them in capitals, and Chromium's accessibility tree named the
          heading in those capitals. */}
      <h2 className="lab" aria-label="The rule this writes">
        The rule this writes
      </h2>
      <div className="rule-fields">
        {/* O175: each `aria-label` below repeats its label's words because
            `.field` draws them in capitals, and Chromium's accessibility
            tree named the control in those capitals. */}
        <label className="field pattern">
          <span>Pattern</span>
          <input
            type="text"
            aria-label="Pattern"
            value={pattern}
            spellCheck={false}
            onChange={(event) => setPattern(event.target.value)}
          />
        </label>
        {/* Under the box, because this is a fact about how wide the thing in
            the box can reach and the box is where widening happens. The panel
            prints `root` for each side well above the form, which says which
            root the material is in but not that the rule is confined to it. */}
        <p className="scope">
          {rule.root_id === null
            ? 'This rule is not tied to a root: however narrow the pattern, it is matched under every one.'
            : ROOT_SCOPE}
        </p>
        <label className="field match-kind">
          <span>Match as</span>
          <select
            aria-label="Match as"
            value={matchKind}
            onChange={(event) => setMatchKind(event.target.value)}
          >
            {including(MATCH_KINDS, matchKind).map((kind) => (
              <option key={kind} value={kind}>
                {kind}
              </option>
            ))}
          </select>
        </label>
        <label className="field edition-key">
          <span>Edition key</span>
          <input
            type="text"
            aria-label="Edition key"
            value={editionKey}
            spellCheck={false}
            onChange={(event) => setEditionKey(event.target.value)}
          />
        </label>
        <label className="field edition-kind">
          <span>Edition kind</span>
          <select
            aria-label="Edition kind"
            value={editionKind}
            onChange={(event) => setEditionKind(event.target.value)}
          >
            {including(EDITION_KINDS, editionKind).map((kind) => (
              <option key={kind} value={kind}>
                {kind === '' ? '(not set)' : editionKindLabel(kind)}
              </option>
            ))}
          </select>
        </label>
        <label className="field language">
          <span>Language</span>
          <input
            type="text"
            aria-label="Language"
            value={language}
            spellCheck={false}
            onChange={(event) => setLanguage(event.target.value)}
          />
        </label>
      </div>
      {/* One element for all four states, present from the first render: a
          live region has to exist before the thing it announces changes, and
          each of the four below is created at the moment its own turn comes.
          `aria-live` rather than `role="status"`, so the two failure
          paragraphs keep the assertive `role="alert"` they need without a
          second live role wrapping them. */}
      <div className="why" id={whyId} aria-live="polite">
        <div className="preview-answer">
          {previewFailure !== undefined ? (
            <p className="preview-failure" role="alert">
              {previewFailure}
            </p>
          ) : preview === undefined ? (
            <p className="checking">Working out what this rule would do…</p>
          ) : reasons.length > 0 ? (
            <ul className="refusals">
              {reasons.map((line) => (
                <li key={line}>{line}</li>
              ))}
            </ul>
          ) : (
            <p className="consequence">
              {consequence(target, candidate, preview)}
            </p>
          )}
        </div>
        <p className="the-fold">{THE_FOLD}</p>
      </div>
      <button
        type="submit"
        className="accept"
        aria-describedby={whyId}
        disabled={
          submission !== 'idle' || preview === undefined || reasons.length > 0
        }
      >
        {submission === 'accepting' ? 'Accepting…' : 'Accept'}
      </button>
      {failure !== undefined && (
        <p className="accept-failure" role="alert">
          {failure}
        </p>
      )}
    </form>
  )
}
