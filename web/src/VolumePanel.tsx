/**
 * A volume's `i` panel as drawn (O283), from `volumePanel.ts`'s state: the
 * Title form and its stamp section, the alignment detail, and an
 * administrator's content match marks and copies.
 */
import {
  type ChangeEvent,
  type ReactNode,
  useEffect,
  useId,
  useRef,
  useState,
} from 'react'
import { copyThumb } from './copies'
import { count } from './count'
import {
  CUSTOM_COVER_ACCEPT,
  deleteEditionCover,
  deleteWorkCover,
  uploadEditionCover,
  uploadWorkCover,
} from './customCovers'
import { useGate } from './gate'
import { HeldButton } from './HeldButton'
import type {
  AlignmentCard,
  ContentMatch,
  CopyCard,
  CopySet,
  EditionCard,
  KeptApart,
  ShownBy,
  WorkCard,
} from './library'
import { splitMatch, undoSplit } from './matches'
import { messageOf } from './message'
import { MetadataEditor } from './MetadataEditor'
import { type PatchResult, patchWork, type WorkEdit } from './metadata'
import { invalidateLibraryViews } from './pageReads'
import { PathWithBreaks } from './PathWithBreaks'
import { Refusal } from './Refusal'
import {
  AUTOMATIC,
  copyGroupOf,
  type CoverFlags,
  type CoverWrites,
  holdsSpare,
  type Detail,
  type Landing,
  type PanelState,
} from './volumePanel'

/**
 * `patchWork`, then every Library view address marked stale: the screen's
 * own read is sent again at once, so the volume's title follows the save, and
 * the grid, home, series and search kept for a later arrival are read then.
 * Only once the save has answered, and succeeded: a read sent before would
 * answer with the title from before it.
 */
async function saveWork(slug: string, fields: WorkEdit): Promise<PatchResult> {
  const saved = await patchWork(slug, fields)
  void invalidateLibraryViews()
  return saved
}

/**
 * One volume's alignment detail (§3's panel), read from the work alone, since
 * a verdict per row of a list would cost a read per row. A pair with no
 * verdict says "not aligned": a blank would say "not loaded". With no
 * alignment, `editionCount` (the tile's own) tells one edition, nothing to
 * pair, from two or more not aligned yet, a normal state: a derive aligns only
 * editions whose files the match pass scored at or above its bar, whether
 * joined by content or by name, and `taiyaku align` aligns others.
 */
function AlignmentPanel({
  editionCount,
  state,
}: {
  editionCount: number
  state:
    | { alignments: AlignmentCard[]; book: boolean }
    | { error: string }
    | undefined
}) {
  if (state === undefined)
    return (
      <div className="alignment-panel">
        <p>Reading…</p>
      </div>
    )
  if ('error' in state)
    return (
      <div className="alignment-panel">
        <p role="alert">{state.error}</p>
      </div>
    )
  if (state.alignments.length === 0)
    return (
      <div className="alignment-panel">
        <p>
          {editionCount < 2
            ? `This ${state.book ? 'book' : 'volume'} has one edition, so there is nothing to pair it with.`
            : 'No alignment recorded.'}
        </p>
      </div>
    )
  return (
    <div className="alignment-panel">
      <ul>
        {state.alignments.map((a) => (
          <li key={`${a.from}→${a.to}`}>
            <span className="pair">
              {a.from} → {a.to}
            </span>{' '}
            {a.verdict === null ? (
              <span className="verdict">not aligned</span>
            ) : (
              <>
                <span className="verdict">{a.verdict}</span>
                {a.paired !== null && a.slots !== null && (
                  <span className="paired">
                    {' '}
                    · {a.paired} of {a.slots}
                  </span>
                )}
              </>
            )}
          </li>
        ))}
      </ul>
    </div>
  )
}

/**
 * A volume number as the series screens write it: `v05`, `v05.5`, and a
 * range by both its ends, `v01–03`.
 */
function volumeTag(volume: number, through?: number | null): string {
  const tag = (n: number) => {
    const text = String(n)
    const dot = text.indexOf('.')
    const whole = dot < 0 ? text : text.slice(0, dot)
    return `${whole.padStart(2, '0')}${dot < 0 ? '' : text.slice(dot)}`
  }
  return `v${tag(volume)}${through == null ? '' : `–${tag(through)}`}`
}

/** An edition the panel marks: one linked by content, and the pair whose Split it offers. */
interface Marked {
  edition: EditionCard
  mark: ContentMatch
}

/** An edition whose copies the panel lists: one holding a spare, or a chapter and none. */
type WithCopies = EditionCard & { copies: CopyCard[] }

/** An edition of a set whose copies are each an edition of their own. */
type InSet = EditionCard & { set: CopySet }

/** One Split as the panel draws it: its pairs, and each volume it keeps this one apart from, once. */
interface KeptSplit {
  split: number
  pairs: number[]
  slugs: string[]
  from: string[]
}

/**
 * `kept` by the Split that set each pair apart, in the order drawn: one line
 * and one Undo per Split, as Undo restores a whole Split.
 */
function bySplit(kept: KeptApart[]): KeptSplit[] {
  const splits: KeptSplit[] = []
  for (const k of kept) {
    let one = splits.find((s) => s.split === k.split)
    if (one === undefined) {
      one = { split: k.split, pairs: [], slugs: [], from: [] }
      splits.push(one)
    }
    one.pairs.push(k.id)
    if (!one.slugs.includes(k.slug)) {
      one.slugs.push(k.slug)
      one.from.push(
        k.volume === null
          ? k.series
          : `${k.series} ${volumeTag(k.volume, k.volume_end)}`,
      )
    }
  }
  return splits
}

/** `names` as a sentence lists them: "a", "a and b", "a, b and c". */
function listed(names: string[]): string {
  if (names.length < 2) return names.join('')
  return `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}`
}

/** Why the shown copy is shown: the step of the pick that put it ahead (copies spec §3). */
const SHOWN_WORDS: Record<ShownBy, string> = {
  pick: 'Shown: picked by hand',
  height: 'Shown: tallest pages',
  pages: 'Shown: most pages',
  name: 'Shown: first by name',
}

/** A page height as a copy's facts give it. */
function heightOf(height: number | null): string {
  return height === null ? 'height unknown' : `${height} px`
}

/**
 * A copy's pages, its page height, and whether it is shown and why, in one
 * line. A shown copy with no step is one no derive has given a reason yet.
 */
function factsOf(c: CopyCard): string {
  const shown = !c.shown
    ? 'Spare'
    : c.shown_by == null
      ? 'Shown'
      : SHOWN_WORDS[c.shown_by]
  return `${count(c.pages, 'page', 'pages')} · ${heightOf(c.height)} · ${shown}`
}

/**
 * How a copy came to its edition. One by content that no pair of its own
 * scored came in with the set another file's pair linked, so it carries no
 * score: the pair is not its own. A chapter found by its name whose pages
 * place it here says so, with its C; a set's card never does.
 */
function foundBy(
  c: Pick<CopyCard, 'how' | 'pair'> & Partial<Pick<CopyCard, 'placed'>>,
): string {
  if (c.how === 'name')
    return c.placed == null
      ? 'Found by its name'
      : `Placed by its pages · ${c.placed.c.toFixed(2)}`
  if (c.how === 'bytes') return 'Same bytes as the shown copy'
  return c.pair === null
    ? 'Came in with its set'
    : `Matched by content · ${c.pair.score.toFixed(2)}`
}

/** Archive extensions a copy's name drops, as a folder's `v01.5` is no extension. */
const ARCHIVE = /\.(cbz|cbr|cb7|zip|rar|7z|epub|pdf)$/i

/**
 * Copy `path` named by as few of its last segments as tell it from every one
 * of `others`, without its archive's extension: `Oshinoko v01b`, or
 * `Gotoubun (2)/Gotoubun v01` beside another directory's `Gotoubun v01`.
 */
function shortName(path: string, others: string[]): string {
  const segments = path.split('/')
  for (let n = 1; n <= segments.length; n++) {
    const tail = segments.slice(-n).join('/')
    const clash = others.some(
      (other) =>
        other !== path && (other === tail || other.endsWith(`/${tail}`)),
    )
    if (!clash) return tail.replace(ARCHIVE, '')
  }
  return path
}

/** One row of an edition's copies. */
interface CopyRow {
  /** The row's file: what it is keyed and named by. */
  path: string
  /** Its bytes, which a pick names and the thumbnail is read by. */
  sha256: string
  facts: ReactNode
  how: string
}

/** One row of a group of copies to choose from. */
interface ChoiceRow extends CopyRow {
  /** A file of the copy shown under the key the pick decides. */
  shown: boolean
  /**
   * The edition a pick of it is sent with, and whether a pick names it now.
   * Absent on a row whose bytes an earlier row offers: a pick names bytes,
   * not a path, so it would be the same choice twice.
   */
  choice?: { key: string; picked: boolean }
}

/**
 * A copy's first page, its path, its facts and how it came to the work, each
 * line's id made from `at`, so a radio can be named and described by them.
 */
function CopyBody({ row, at }: { row: CopyRow; at: string }) {
  return (
    <>
      <img
        className="copy-thumb"
        src={copyThumb(row.sha256)}
        alt=""
        loading="lazy"
      />
      <span className="copy-text">
        <span className="copy-path" id={`${at}-path`}>
          <PathWithBreaks path={row.path} />
        </span>
        <span className="copy-facts" id={`${at}-facts`}>
          {row.facts}
        </span>
        <span className="copy-how" id={`${at}-how`}>
          {row.how}
        </span>
      </span>
    </>
  )
}

/**
 * An edition's files where it holds no spare, so there is no copy to choose:
 * one plain list, with no radio, no Automatic and nothing to save. Only an
 * edition holding a chapter is sent its files so, and each row says how its
 * chapter came to the volume, its pages' placement among them. Every file
 * is shown, so none stands out by weight as a group's shown copy does.
 */
function CopyList({ legend, rows }: { legend: ReactNode; rows: CopyRow[] }) {
  const id = useId()
  return (
    <fieldset className="copies copy-list">
      <legend>{legend}</legend>
      <ol>
        {rows.map((row, i) => (
          <li key={row.path} className="copy">
            <span className="copy-body">
              <CopyBody row={row} at={`${id}-${i}`} />
            </span>
          </li>
        ))}
      </ol>
    </fieldset>
  )
}

/**
 * One set of copies as a radio group, only one copy being shown: Automatic,
 * naming the copy it picks (`automatic`, a digest), then each copy's row.
 * The radio checked is the latest choice not yet stored (`chosen`), else the
 * stored state. A choice is applied at once by `onChoose`, which the panel's
 * state sends one at a time, the latest after (`PanelState.chooseCopy`).
 * Nothing is disabled, so focus stays on the radio the person is on.
 */
function CopyChoices({
  legend,
  rows,
  automatic,
  stored,
  chosen,
  onChoose,
  group,
}: {
  /** Tells this group's radios from every other group's in the panel. */
  group: string
  legend: ReactNode
  rows: ChoiceRow[]
  automatic: string | undefined
  stored: string
  chosen: string | undefined
  onChoose: (choice: string) => void
}) {
  const id = useId()
  const offered = rows.filter(
    (row): row is ChoiceRow & { choice: { key: string; picked: boolean } } =>
      row.choice !== undefined,
  )
  const shown =
    chosen === AUTOMATIC || offered.some((row) => row.sha256 === chosen)
      ? (chosen as string)
      : stored
  const paths = offered.map((row) => row.path)
  const now = offered.find((row) => row.sha256 === automatic)
  return (
    <fieldset className="copies" aria-busy={chosen !== undefined}>
      <legend>{legend}</legend>
      <p className="copy-automatic">
        <label>
          <input
            type="radio"
            name={id}
            value={AUTOMATIC}
            data-choice={`${group}:${AUTOMATIC}`}
            checked={shown === AUTOMATIC}
            onChange={() => {
              onChoose(AUTOMATIC)
            }}
          />
          Automatic
          {now !== undefined && ` (picks ${shortName(now.path, paths)})`}
        </label>
      </p>
      <ol>
        {rows.map((row, i) => {
          const at = `${id}-${i}`
          const body = <CopyBody row={row} at={at} />
          return (
            <li
              key={row.path}
              className="copy"
              data-shown={row.shown ? '' : undefined}
            >
              {row.choice === undefined ? (
                <>
                  <span className="copy-radio" />
                  <span className="copy-body">{body}</span>
                </>
              ) : (
                <>
                  <input
                    type="radio"
                    className="copy-radio"
                    id={at}
                    name={id}
                    value={row.sha256}
                    data-choice={`${group}:${row.sha256}`}
                    checked={shown === row.sha256}
                    aria-labelledby={`${at}-path`}
                    aria-describedby={`${at}-facts ${at}-how`}
                    onChange={() => {
                      onChoose(row.sha256)
                    }}
                  />
                  <label className="copy-body" htmlFor={at}>
                    {body}
                  </label>
                </>
              )}
            </li>
          )
        })}
      </ol>
    </fieldset>
  )
}

/**
 * The pair whose Split an edition's mark offers: the one that joined it, else
 * that of its first copy by content a pair scored, as the edition holds that
 * link too. A link belongs to the whole set (copies spec §4), and any of its
 * pairs split takes the set off the work, so each linked edition offers one
 * Split, on its mark, and no copy's row offers another.
 */
function markOf(e: EditionCard): ContentMatch | undefined {
  if (e.matched != null) return e.matched
  return (
    e.copies?.find((c) => c.how === 'content' && c.pair !== null)?.pair ??
    undefined
  )
}

/**
 * What a Split of edition `e` asks, among `editions`: what its confirm and
 * group name, and the question. It names everything that leaves: every other
 * edition of its set where its copies are each an edition, or how many files
 * the edition holds where it has spares. `noun` is what the question calls
 * the work: a book in no series, else a volume.
 */
function splitWords(
  e: EditionCard,
  editions: EditionCard[],
  noun: string,
): { names: string; question: string } {
  const set = e.set
  const others =
    set === undefined
      ? []
      : editions
          .filter((o) => o.key !== e.key && o.set?.key === set.key)
          .map((o) => o.key)
  if (others.length > 0) {
    const go =
      others.length === 1 ? 'goes with it, as a copy' : 'go with it, as copies'
    return {
      names: listed([e.key, ...others]),
      question: `Split ${e.key} off this ${noun}? ${listed(others)} ${go} of the same ${noun}: their files go back to where their names put them, unless they match another book or volume.`,
    }
  }
  const files = e.copies?.length ?? 0
  if (files > 1) {
    return {
      names: e.key,
      question: `Split ${e.key} off this ${noun}? Its ${files} files go back to where their names put them, unless they match another book or volume.`,
    }
  }
  return {
    names: e.key,
    question: `Split ${e.key} off this ${noun}? Its file goes back to where its own name puts it, unless it matches another book or volume.`,
  }
}

/**
 * Each set whose copies are each an edition of their own, as the key its
 * best keeps and its editions, that one first, then the rest as listed.
 */
function setsOf(editions: EditionCard[]): { key: string; editions: InSet[] }[] {
  const sets: { key: string; editions: InSet[] }[] = []
  for (const e of editions) {
    if (e.set === undefined) continue
    const key = e.set.key
    let one = sets.find((s) => s.key === key)
    if (one === undefined) {
      one = { key, editions: [] }
      sets.push(one)
    }
    if (e.key === key) one.editions.unshift(e as InSet)
    else one.editions.push(e as InSet)
  }
  return sets.filter((s) => s.editions.length > 1)
}

/**
 * A volume's content matches and copies, an administrator's (spec §6, copies
 * spec §8): each linked edition's score and its one Split, one Undo per Split
 * that kept the volume apart, a radio group of copies for each edition
 * holding a spare and each set of copy editions, and a list with no choice
 * for an edition of chapters holding none. Each press derives the whole store,
 * so `onAnswer` reads the views drawn and the volume again. One press out at a
 * time, held by a ref too: the hold is drawn only after a render, and two
 * presses inside one would send twice.
 */
function MatchMarks({
  slug,
  editions,
  kept,
  book,
  state,
}: {
  slug: string
  editions: EditionCard[]
  kept: KeptApart[]
  /** Whether the work is in no series, so the question calls it a book. */
  book: boolean
  state: PanelState
}) {
  /** The key of the edition whose Split is asking to be confirmed. */
  const [asking, setAsking] = useState<string | undefined>()
  /** The press out: `split:<key>`, `undo:<split>`, `pick:<sha256>` or `unpick:<sha256>`. */
  const out = state.out[slug]
  /** Why the last press was refused. */
  const failure = state.refused[slug]
  const root = useRef<HTMLDivElement>(null)
  /** Set as Cancel closes a question: that edition's Split… takes focus back. */
  const backTo = useRef<string | undefined>(undefined)
  useEffect(() => {
    const key = backTo.current
    if (asking !== undefined || key === undefined) return
    backTo.current = undefined
    const splits = root.current?.querySelectorAll<HTMLButtonElement>(
      'button[name="split"]',
    )
    ;[...(splits ?? [])].find((b) => b.dataset.key === key)?.focus()
  }, [asking])
  const marked = editions.flatMap((edition): Marked[] => {
    const mark = markOf(edition)
    return mark === undefined ? [] : [{ edition, mark }]
  })
  const withCopies = editions.filter(
    (e): e is WithCopies => e.copies !== undefined && e.copies.length > 0,
  )
  const sets = setsOf(editions)
  if (
    marked.length === 0 &&
    kept.length === 0 &&
    withCopies.length === 0 &&
    sets.length === 0
  )
    return null
  const noun = book ? 'book' : 'volume'

  /** Sends `press` as the volume's one press out, unless one is. */
  const send = (what: string, press: () => Promise<Landing>) => {
    state.press(slug, what, press, () => {
      // The question goes as the Split answers, and with it the button that
      // had focus, which the panel holds until the read lands.
      const question = root.current?.querySelector('.split-confirm')
      if (question?.contains(document.activeElement)) state.focusPanel()
      setAsking(undefined)
    })
  }

  return (
    <div className="match-marks" ref={root}>
      {(marked.length > 0 || kept.length > 0) && (
        <ul>
          {marked.map(({ edition: e, mark }) => {
            // Split asks first, as it moves an edition, and every copy of
            // its set, off the volume at once; Undo only lets the derive
            // join that Split's pairs again.
            const words = splitWords(e, editions, noun)
            return (
              <li key={e.key}>
                <div className="mark">
                  <p>
                    <span className="pair">{e.key}</span> matched by content ·{' '}
                    {mark.score.toFixed(2)}
                  </p>
                  <HeldButton
                    type="button"
                    name="split"
                    data-key={e.key}
                    data-pair={mark.id}
                    held={out !== undefined || asking === e.key}
                    onClick={() => {
                      state.forgetRefusal(slug)
                      setAsking(e.key)
                    }}
                  >
                    Split…
                  </HeldButton>
                </div>
                {asking === e.key && (
                  <div
                    className="split-confirm"
                    role="group"
                    aria-label={`Split ${words.names} off this ${noun}`}
                  >
                    <p>{words.question}</p>
                    <div className="split-actions">
                      <HeldButton
                        type="button"
                        className="confirm"
                        name="confirm-split"
                        held={out !== undefined}
                        onClick={() => {
                          send(`split:${e.key}`, () =>
                            splitMatch(mark.id, slug, e.key).then(
                              (answer): Landing => ({
                                name: 'undo-split',
                                pairs: answer.split,
                              }),
                            ),
                          )
                        }}
                      >
                        {out === `split:${e.key}`
                          ? 'Splitting…'
                          : `Split ${words.names}`}
                      </HeldButton>
                      <HeldButton
                        type="button"
                        name="cancel-split"
                        held={out !== undefined}
                        onClick={() => {
                          backTo.current = e.key
                          setAsking(undefined)
                        }}
                      >
                        Cancel
                      </HeldButton>
                    </div>
                  </div>
                )}
              </li>
            )
          })}
          {bySplit(kept).map((s) => (
            <li key={`split-${s.split}`}>
              <div className="mark">
                <p>kept apart from {listed(s.from)}</p>
                <HeldButton
                  type="button"
                  name="undo-split"
                  data-pair={s.pairs[0]}
                  held={out !== undefined}
                  onClick={() => {
                    send(`undo:${s.split}`, () =>
                      undoSplit(s.pairs[0]).then(
                        (): Landing => ({ name: 'split', pairs: s.pairs }),
                      ),
                    )
                  }}
                >
                  {out === `undo:${s.split}` ? 'Undoing…' : 'Undo'}
                </HeldButton>
              </div>
            </li>
          ))}
        </ul>
      )}
      {withCopies.map((e) => {
        if (!holdsSpare(e.copies))
          return (
            <CopyList
              key={e.key}
              legend={
                <>
                  Chapters in <span className="pair">{e.key}</span>
                </>
              }
              rows={e.copies.map((c) => ({
                path: c.path,
                sha256: c.sha256,
                facts: factsOf(c),
                how: foundBy(c),
              }))}
            />
          )
        const shown = e.copies.find((c) => c.shown)?.sha256
        const picked = e.copies.some((c) => c.picked)
        const seen = new Set<string>()
        return (
          <CopyChoices
            key={e.key}
            group={`copies:${e.key}`}
            legend={
              <>
                Copies of <span className="pair">{e.key}</span>
              </>
            }
            rows={e.copies.map((c) => {
              const first = !seen.has(c.sha256)
              seen.add(c.sha256)
              return {
                path: c.path,
                sha256: c.sha256,
                facts: factsOf(c),
                how: foundBy(c),
                shown: c.shown,
                choice:
                  first && !c.chapter
                    ? { key: e.key, picked: c.picked }
                    : undefined,
              }
            })}
            automatic={picked ? e.automatic : shown}
            stored={
              copyGroupOf(editions, `copies:${e.key}`)?.stored ?? AUTOMATIC
            }
            chosen={state.choices[slug]?.[`copies:${e.key}`]}
            onChoose={(choice) => {
              state.chooseCopy(slug, `copies:${e.key}`, choice)
            }}
          />
        )
      })}
      {sets.map((s) => {
        const plain = s.editions.find((e) => e.key === s.key)
        const picked = s.editions.some((e) => e.set.picked)
        return (
          <CopyChoices
            key={s.key}
            group={`set:${s.key}`}
            legend={
              <>
                Copies of <span className="pair">{s.key}</span>, each an edition
                of its own
              </>
            }
            rows={s.editions.map((e) => ({
              path: e.set.path,
              sha256: e.set.sha256,
              facts: (
                <>
                  <span className="pair">{e.key}</span> ·{' '}
                  {count(e.pages, 'page', 'pages')} · {heightOf(e.set.height)}
                </>
              ),
              how: foundBy(e.set),
              shown: e.key === s.key,
              choice: e.set.chapter
                ? undefined
                : { key: e.key, picked: e.set.picked },
            }))}
            automatic={picked ? plain?.automatic : plain?.set.sha256}
            stored={copyGroupOf(editions, `set:${s.key}`)?.stored ?? AUTOMATIC}
            chosen={state.choices[slug]?.[`set:${s.key}`]}
            onChoose={(choice) => {
              state.chooseCopy(slug, `set:${s.key}`, choice)
            }}
          />
        )
      })}
      {failure !== undefined && <Refusal>{failure}</Refusal>}
    </div>
  )
}

const WORK_COVER_TARGET = 'work'
const editionCoverTarget = (key: string) => `edition:${key}`

/** Work and per-edition custom cover controls, an administrator's only. */
function CoverEditor({
  work: w,
  known,
  flags,
  writes,
  onUpdated,
}: {
  work: WorkCard
  known: Detail | undefined
  flags: CoverFlags | undefined
  writes: CoverWrites
  onUpdated: (edition: string | undefined, customCover: boolean) => void
}) {
  const [target, setTarget] = useState(WORK_COVER_TARGET)
  const [failure, setFailure] = useState<string>()
  const fileInput = useRef<HTMLInputElement>(null)
  const busy = writes.busy.get(w.slug)

  const detail = known !== undefined && !('error' in known) ? known : undefined
  // A derive can move an edition to another work. After a failed detail read,
  // only the tile's current editions can be offered as targets.
  const editions = detail?.editions ?? w.editions
  const editionHasCustomCover = (edition: EditionCard) =>
    flags?.editions.get(edition.key) ?? edition.custom_cover ?? false
  const showTarget = editions.length > 1 || editions.some(editionHasCustomCover)

  const selectedEdition =
    !showTarget || target === WORK_COVER_TARGET
      ? undefined
      : editions.find((e) => editionCoverTarget(e.key) === target)
  const selectedTarget =
    selectedEdition === undefined ? WORK_COVER_TARGET : target
  if (selectedTarget !== target) {
    setTarget(selectedTarget)
  }

  const workCustomCover =
    flags?.work ?? detail?.custom_cover ?? w.custom_cover ?? false
  const selectedEditionCustomCover =
    selectedEdition !== undefined && editionHasCustomCover(selectedEdition)
  const hasCustomCover =
    selectedEdition === undefined ? workCustomCover : selectedEditionCustomCover
  const inheritsWorkCover =
    selectedEdition !== undefined &&
    !selectedEditionCustomCover &&
    workCustomCover

  const runCoverAction = async (
    kind: 'upload' | 'reset',
    editionKey: string | undefined,
    action: () => Promise<{ custom_cover: boolean }>,
  ) => {
    const release = writes.begin(w.slug, kind)
    if (release === undefined) return
    setFailure(undefined)
    try {
      const result = await action()
      void invalidateLibraryViews()
      onUpdated(editionKey, result.custom_cover)
    } catch (err: unknown) {
      setFailure(messageOf(err))
    } finally {
      release()
    }
  }

  const onFileChange = (event: ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0]
    event.target.value = ''
    if (file === undefined) return
    const editionKey = selectedEdition?.key
    void runCoverAction('upload', editionKey, () =>
      editionKey === undefined
        ? uploadWorkCover(w.slug, file)
        : uploadEditionCover(w.slug, editionKey, file),
    )
  }

  const onReset = () => {
    const editionKey = selectedEdition?.key
    void runCoverAction('reset', editionKey, () =>
      editionKey === undefined
        ? deleteWorkCover(w.slug)
        : deleteEditionCover(w.slug, editionKey),
    )
  }

  return (
    <section className="cover-editor" aria-label="Cover">
      <h3>Cover</h3>
      {showTarget && (
        <label className="cover-target">
          <span>Target</span>
          <select
            value={selectedTarget}
            disabled={busy !== undefined}
            onChange={(event) => {
              setTarget(event.target.value)
              setFailure(undefined)
            }}
          >
            <option value={WORK_COVER_TARGET}>Whole work (all editions)</option>
            {editions.map((e) => (
              <option key={e.key} value={editionCoverTarget(e.key)}>
                {e.label && e.label !== e.key ? `${e.label} (${e.key})` : e.key}
              </option>
            ))}
          </select>
        </label>
      )}
      {inheritsWorkCover && (
        <p className="cover-note">Inheriting the whole work’s custom cover.</p>
      )}
      <div className="cover-actions">
        <button
          type="button"
          disabled={busy !== undefined}
          onClick={() => {
            fileInput.current?.click()
          }}
        >
          {busy === 'upload'
            ? 'Uploading…'
            : hasCustomCover
              ? 'Replace cover'
              : 'Upload cover'}
        </button>
        {(hasCustomCover || busy === 'reset') && (
          <button type="button" disabled={busy !== undefined} onClick={onReset}>
            {busy === 'reset' ? 'Resetting…' : 'Reset to built-in'}
          </button>
        )}
      </div>
      <input
        ref={fileInput}
        type="file"
        accept={CUSTOM_COVER_ACCEPT}
        disabled={busy !== undefined}
        hidden
        onChange={onFileChange}
      />
      {failure !== undefined && (
        <p className="cover-failure" role="alert">
          {failure}
        </p>
      )}
    </section>
  )
}

/**
 * The open volume's panel, `state.box`: the Title form and its stamp
 * section and cover controls where the account may edit, the alignment detail
 * and the content match marks, then the screen's `foot`. One block, so that
 * a pointer's reveal can ask whether focus is in it. `id` is for a screen
 * that draws the panel away from its `i`, which then names it in
 * `aria-controls`; `onFocusCapture` and `onMouseEnter` for one that draws it
 * outside its tile, which then hears there what a tile hears of its nested
 * panel.
 */
export function VolumePanel({
  state,
  work: w,
  foot,
  id,
  onFocusCapture,
  onMouseEnter,
}: {
  state: PanelState
  work: WorkCard
  foot?: ReactNode
  id?: string
  onFocusCapture?: () => void
  onMouseEnter?: (event: React.MouseEvent<HTMLDivElement>) => void
}) {
  // **Admin, because every metadata PATCH route is** (`routes.rs`'s grant
  // table). Rendering the affordance to a reader would invite a correction
  // and then answer 403, which is worse than not offering it.
  const mayEdit = useGate()?.who.admin === true
  // **The column alone, never `admin || can_stamp`.** O86 folds `admin` into
  // every capability that widens what an account may read; this one decides
  // whether it may rewrite files taiyaku does not own, which an admin role
  // does not answer for (`Me` in `api.ts`, design doc §1.1), and the server
  // answers that write with 403 to an administrator without the column.
  // `mayEdit` already requires `admin`, so the section needs both, which is
  // narrower than either alone, by intent.
  const mayStamp = useGate()?.who.can_stamp === true
  /** The open panel's detail, once it has been read. */
  const known = state.detail[w.slug]
  return (
    // biome-ignore lint/a11y/noStaticElementInteractions: focus and the pointer arriving choose the panel's tile, as that tile's `li` hears them on the series page; the panel is no control itself.
    <div
      ref={state.box}
      id={id}
      className="tile-panel"
      onFocusCapture={onFocusCapture}
      onMouseEnter={onMouseEnter}
    >
      {mayEdit && (
        // **In the panel, not beside the title** — C3 §5's "contextual, from
        // the thing being corrected": the correction is prompted by looking at
        // a volume, and this is the surface a volume already opens. There is no
        // metadata screen to navigate to.
        //
        // A save reads the screen's works again (`saveWork`), so the tile's
        // title follows it; the field keeps the title as typed (O283).
        <MetadataEditor
          // Keyed by volume, as the editor takes its title once: a panel
          // that moves to another tile draws a fresh one.
          key={w.slug}
          ref={state.editor}
          slug={w.slug}
          title={w.title}
          onPatch={saveWork}
          canStamp={mayStamp}
        />
      )}
      {mayEdit && (
        <CoverEditor
          key={`cover:${w.slug}`}
          work={w}
          known={known}
          flags={state.coverFlags[w.slug]}
          writes={state.coverWrites}
          onUpdated={(edition, customCover) =>
            state.coverChanged(w.slug, edition, customCover)
          }
        />
      )}
      {mayEdit ? (
        // One section for how the volume's editions relate: the alignment
        // lines, then the content match marks under them, set off by a rule
        // above and below. Not one row per edition: an alignment is a stored
        // pair of any two keys (`browse::alignments_of`), not each edition
        // against the hub. A reader, sent no marks, keeps the bare alignment
        // detail.
        <section className="edition-group" aria-label="Editions">
          <AlignmentPanel editionCount={w.editions.length} state={known} />
          {known !== undefined && !('error' in known) && (
            // Keyed by volume, so a press's confirmation or refusal never shows
            // under another volume's marks.
            <MatchMarks
              key={w.slug}
              slug={w.slug}
              editions={known.editions}
              kept={known.kept_apart}
              book={known.book}
              state={state}
            />
          )}
        </section>
      ) : (
        <AlignmentPanel editionCount={w.editions.length} state={known} />
      )}
      {foot}
    </div>
  )
}
