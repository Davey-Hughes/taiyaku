/**
 * The `/works/:slug` curation screen (admin-only): volume copy picks and
 * content-match splits, ordered chapter lines with placement provenance
 * (`Read`, `Split…`, `Put in a volume…`, `Undo`), chapter-copy pick radios,
 * modal copy-page inspection, and the unified `Kept apart` list.
 */
import {
  Fragment,
  type ReactNode,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import { Link, useLocation, useParams } from 'react-router'
import type { AssetVersions } from './api'
import { copyAssetVersion } from './assetVersion'
import { BENEATH_ADDRESS, CAME_FROM, useBack } from './back'
import { CopyPageInspector, type InspectedCopy } from './CopyPageInspector'
import { statusOf } from './config'
import { copyThumb, pickCopy, unpickCopy } from './copies'
import { count } from './count'
import { useGate } from './gate'
import { HeldButton } from './HeldButton'
import { useDrawnWait } from './hooks'
import { landFocus } from './landFocus'
import {
  deleteChapterPlacement,
  putChapterPlacement,
  splitChapterMatch,
  splitMatch,
  undoChapterSplit,
  undoSplit,
} from './matches'
import { messageOf, sentenceOf } from './message'
import {
  invalidateLibraryViews,
  invalidateLibraryViewsExcept,
  workCurationRead,
} from './pageReads'
import { PathWithBreaks } from './PathWithBreaks'
import { invalidate, writeRead } from './reads'
import { Refusal } from './Refusal'
import { useKeptScroll } from './scrollKeeper'
import { PageLoading } from './settingsLayout'
import { useDocumentTitle } from './title'
import { usePage } from './usePage'
import {
  AUTOMATIC,
  bySplit,
  type ChapterLine,
  chapterPickedSha,
  compareCopyOrder,
  type EditionCuration,
  fetchWorkCuration,
  filterTargetVolumes,
  heightOf,
  type KeptSplit,
  markOf,
  placementText,
  readerCurationUrl,
  setHow,
  setsOf,
  SHOWN_WORDS,
  shortName,
  spareHow,
  splitWords,
  type TargetVolume,
  targetVolumeOptionLabel,
  type VolumeCopyCard,
  volumeCopyHow,
  volumeTag,
  type WorkCuration as WorkCurationData,
  workLabel,
} from './workCuration'

interface ChoiceRow {
  path: string
  sha256: string
  pages: number
  label?: string
  facts: ReactNode
  how: ReactNode
  shown: boolean
  choice?: { key: string; picked: boolean }
  actions?: ReactNode
}

function CopyThumb({
  sha256,
  path,
  label,
  pages,
  eager,
  assetVersions,
  onInspect,
}: {
  sha256: string
  path: string
  label?: string
  pages: number
  eager: boolean
  assetVersions?: AssetVersions
  onInspect: (copy: InspectedCopy) => void
}) {
  const display = label ?? shortName(path, [])
  const version = copyAssetVersion(
    sha256,
    0,
    assetVersions?.tile,
    path,
    assetVersions?.render_tags,
  )
  return (
    <button
      type="button"
      className="copy-thumb-button"
      aria-label={`Inspect pages of ${path}`}
      onClick={(event) => {
        onInspect({
          sha256,
          label: display,
          path,
          pages,
          returnFocusTo: event.currentTarget,
        })
      }}
    >
      <img
        className="copy-thumb"
        src={copyThumb(sha256, version)}
        alt=""
        loading={eager ? 'eager' : 'lazy'}
      />
    </button>
  )
}

function CopyText({
  row,
  at,
}: {
  row: { path: string; facts: ReactNode; how: ReactNode }
  at: string
}) {
  return (
    <>
      <span className="copy-path" id={`${at}-path`}>
        <PathWithBreaks path={row.path} />
      </span>
      <span className="copy-facts" id={`${at}-facts`}>
        {row.facts}
      </span>
      <span className="copy-how" id={`${at}-how`}>
        {row.how}
      </span>
    </>
  )
}

function CopyList({
  legend,
  rows,
  onInspect,
  eager = true,
  assetVersions,
  chapterCopies = false,
}: {
  legend: ReactNode
  rows: ChoiceRow[]
  onInspect: (copy: InspectedCopy) => void
  eager?: boolean
  assetVersions?: AssetVersions
  chapterCopies?: boolean
}) {
  const idPrefix = useId()
  const sortedRows = [...rows].sort(compareCopyOrder)
  return (
    <fieldset
      className={
        chapterCopies ? 'copies copy-list chapter-copies' : 'copies copy-list'
      }
    >
      <legend>{legend}</legend>
      <ol>
        {sortedRows.map((row, idx) => (
          <li
            key={`${row.sha256}:${row.path}`}
            className="copy"
            data-shown={row.shown ? '' : undefined}
          >
            <div className="copy-body">
              <CopyThumb
                sha256={row.sha256}
                path={row.path}
                label={row.label}
                pages={row.pages}
                eager={eager}
                assetVersions={assetVersions}
                onInspect={onInspect}
              />
              <span className="copy-text">
                <CopyText row={row} at={`${idPrefix}-${idx}`} />
              </span>
              {row.actions !== undefined && (
                <div className="copy-row-actions">{row.actions}</div>
              )}
            </div>
          </li>
        ))}
      </ol>
    </fieldset>
  )
}

function CopyRadioGroup({
  group,
  legend,
  rows,
  automatic,
  stored,
  chosen,
  onChoose,
  onInspect,
  eager = true,
  assetVersions,
  showAutomaticPickName = true,
  chapterCopies = false,
}: {
  group: string
  legend: ReactNode
  rows: ChoiceRow[]
  automatic: string | undefined
  stored: string
  chosen: string | undefined
  onChoose: (choice: string) => void
  onInspect: (copy: InspectedCopy) => void
  eager?: boolean
  assetVersions?: AssetVersions
  showAutomaticPickName?: boolean
  chapterCopies?: boolean
}) {
  const idPrefix = useId()
  const sortedRows = [...rows].sort(compareCopyOrder)
  const offered = sortedRows.filter(
    (row): row is ChoiceRow & { choice: { key: string; picked: boolean } } =>
      row.choice !== undefined,
  )
  const shown =
    chosen === AUTOMATIC || offered.some((row) => row.sha256 === chosen)
      ? (chosen as string)
      : stored
  const paths = offered.map((row) => row.path)
  const autoRow = showAutomaticPickName
    ? offered.find((row) => row.sha256 === automatic)
    : undefined
  return (
    <fieldset
      className={chapterCopies ? 'copies chapter-copies' : 'copies'}
      aria-busy={chosen !== undefined}
    >
      <legend>{legend}</legend>
      <p className="copy-automatic">
        <label>
          <input
            type="radio"
            name={idPrefix}
            value={AUTOMATIC}
            data-choice={`${group}:${AUTOMATIC}`}
            checked={shown === AUTOMATIC}
            onChange={() => {
              onChoose(AUTOMATIC)
            }}
          />
          Automatic
          {autoRow !== undefined &&
            ` (picks ${shortName(autoRow.path, paths)})`}
        </label>
      </p>
      <ol>
        {sortedRows.map((row, i) => {
          const at = `${idPrefix}-${i}`
          return (
            <li
              key={`${row.sha256}:${row.path}`}
              className="copy"
              data-shown={row.shown ? '' : undefined}
            >
              {row.choice === undefined ? (
                <>
                  <span className="copy-radio" />
                  <div className="copy-body">
                    <CopyThumb
                      sha256={row.sha256}
                      path={row.path}
                      label={row.label}
                      pages={row.pages}
                      eager={eager}
                      assetVersions={assetVersions}
                      onInspect={onInspect}
                    />
                    <span className="copy-text">
                      <CopyText row={row} at={at} />
                    </span>
                    {row.actions !== undefined && (
                      <div className="copy-row-actions">{row.actions}</div>
                    )}
                  </div>
                </>
              ) : (
                <>
                  <input
                    type="radio"
                    className="copy-radio"
                    id={at}
                    name={idPrefix}
                    value={row.sha256}
                    data-choice={`${group}:${row.sha256}`}
                    checked={shown === row.sha256}
                    aria-labelledby={`${at}-path`}
                    aria-describedby={`${at}-facts ${at}-how`}
                    onChange={() => {
                      onChoose(row.sha256)
                    }}
                  />
                  {/* Keep the inspector button outside <label> so inspecting pages never toggles the radio. */}
                  <div className="copy-body">
                    <CopyThumb
                      sha256={row.sha256}
                      path={row.path}
                      label={row.label}
                      pages={row.pages}
                      eager={eager}
                      assetVersions={assetVersions}
                      onInspect={onInspect}
                    />
                    <label className="copy-text" htmlFor={at}>
                      <CopyText row={row} at={at} />
                    </label>
                    {row.actions !== undefined && (
                      <div className="copy-row-actions">{row.actions}</div>
                    )}
                  </div>
                </>
              )}
            </li>
          )
        })}
      </ol>
    </fieldset>
  )
}

function splitConfirmText(
  label: string,
  hasSpares: boolean,
): { title: string; question: string; button: string } {
  return {
    title: `Split ${label} off this volume`,
    question: hasSpares
      ? `Split ${label} off this volume? This chapter and any linked copies go back to their chapter entry (unless their names put them elsewhere), and their pages will not place them here again.`
      : `Split ${label} off this volume? It goes back to its chapter entry (unless its name puts it elsewhere), and its pages will not place it here again.`,
    button: `Split ${label}`,
  }
}

interface RetiredDestination {
  slug: string
  label: string
  kind: 'moved' | 'rejoined'
}

export function WorkCuration() {
  const { slug } = useParams()
  return <WorkCurationBody key={slug ?? ''} slug={slug} />
}

function WorkCurationBody({ slug }: { slug: string | undefined }) {
  const location = useLocation()
  const back = useBack()
  const assetVersions = useGate()?.who.asset_versions

  const workAddress = `${location.pathname}${location.search}`
  const readerState = {
    [CAME_FROM]: workAddress,
    [BENEATH_ADDRESS]: workAddress,
  }

  const curationRead =
    slug !== undefined && slug.length > 0 ? workCurationRead(slug) : undefined
  const {
    ready,
    answers: [curationAnswer],
    failures: [readFailure],
  } = usePage<[WorkCurationData]>(curationRead ? [curationRead] : [])

  const [retired, setRetired] = useState<
    | {
        series: { id: number; title: string } | null
        destination?: RetiredDestination
        wasEntry: boolean
      }
    | undefined
  >()

  const [busy, setBusy] = useState<string | undefined>()
  const busyRef = useRef(false)
  const busyDrawn = useDrawnWait(busy !== undefined)
  const [refusal, setRefusal] = useState<string | undefined>()
  const [askingSplit, setAskingSplit] = useState<string | undefined>()
  const [placingKey, setPlacingKey] = useState<string | undefined>()
  const [targetSlug, setTargetSlug] = useState('')
  const [targetQuery, setTargetQuery] = useState('')
  const [targetOpen, setTargetOpen] = useState(false)
  const [activeTargetIndex, setActiveTargetIndex] = useState(-1)
  const targetComboboxId = useId()
  const targetInputRef = useRef<HTMLInputElement>(null)
  const [inspected, setInspected] = useState<InspectedCopy | undefined>()

  const [pendingChoices, setPendingChoices] = useState<Record<string, string>>(
    {},
  )
  const choicesRef = useRef<Record<string, string>>({})
  const choiceOutRef = useRef<{ group: string; choice: string } | undefined>(
    undefined,
  )
  const latestCuration = useRef<WorkCurationData | undefined>(undefined)

  const rootRef = useRef<HTMLDivElement>(null)
  const retiredRef = useRef<HTMLDivElement>(null)
  const returnFocus = useRef<string | undefined>(undefined)
  const postFocusRef = useRef<
    | { kind: 'selector'; selectors: string[] }
    | { kind: 'chapter-index'; edKey: string; index: number }
    | { kind: 'root' }
    | undefined
  >(undefined)
  const [focusTick, setFocusTick] = useState(0)
  const fetchIdRef = useRef(0)

  // Invalidate in-flight mutations synchronously on unmount commit so settled
  // microtasks from a departing slug cannot observe a matching fetch id.
  useLayoutEffect(() => {
    return () => {
      fetchIdRef.current += 1
    }
  }, [])

  const isRetired = retired !== undefined
  const curation = !isRetired && ready ? curationAnswer : undefined
  useLayoutEffect(() => {
    latestCuration.current = curation
  }, [curation])
  const loadError =
    slug === undefined || slug.length === 0
      ? 'No work specified.'
      : !isRetired && curation === undefined && readFailure !== undefined
        ? sentenceOf(readFailure)
        : undefined
  const loading =
    slug !== undefined &&
    slug.length > 0 &&
    !isRetired &&
    !ready &&
    loadError === undefined
  const loadingDrawn = useDrawnWait(loading)
  useKeptScroll(ready)

  const titleLabel = curation
    ? curation.series !== null
      ? `${curation.series.title} — ${workLabel(curation)}`
      : workLabel(curation)
    : 'Chapters & copies'
  useDocumentTitle(titleLabel)

  useEffect(() => {
    const selector = returnFocus.current
    if (
      askingSplit !== undefined ||
      placingKey !== undefined ||
      selector === undefined
    ) {
      return
    }
    returnFocus.current = undefined
    rootRef.current?.querySelector<HTMLElement>(selector)?.focus()
  }, [askingSplit, placingKey])

  useEffect(() => {
    if (placingKey === undefined) return
    targetInputRef.current?.focus({ preventScroll: true })
  }, [placingKey])

  useEffect(() => {
    if (placingKey === undefined || !targetOpen || activeTargetIndex < 0) return
    document
      .getElementById(`${targetComboboxId}-opt-${activeTargetIndex}`)
      ?.scrollIntoView?.({ block: 'nearest' })
  }, [placingKey, targetOpen, activeTargetIndex, targetComboboxId])

  // biome-ignore lint/correctness/useExhaustiveDependencies: `focusTick` triggers focus landing after refreshed state commits while reading current refs/state.
  useEffect(() => {
    const plan = postFocusRef.current
    if (plan === undefined) return
    postFocusRef.current = undefined
    const root = rootRef.current
    if (root === null) return
    const now = document.activeElement
    if (now !== null && now !== document.body && !root.contains(now)) return
    if (isRetired) {
      landFocus(retiredRef.current ?? root)
      return
    }
    if (plan.kind === 'selector') {
      for (const selector of plan.selectors) {
        const target = root.querySelector<HTMLElement>(selector)
        if (target !== null) {
          target.focus({ preventScroll: true })
          return
        }
      }
      landFocus(root)
      return
    }
    if (plan.kind === 'chapter-index') {
      const edEl = [
        ...root.querySelectorAll<HTMLElement>('.chapter-edition'),
      ].find((el) => el.dataset.edition === plan.edKey)
      const rows = edEl?.querySelectorAll<HTMLElement>('.chapter-row')
      if (rows !== undefined && rows.length > 0) {
        const targetRow = rows[Math.min(plan.index, rows.length - 1)]
        const actionBtn = targetRow?.querySelector<HTMLElement>(
          '.chapter-actions button, .copies input[type="radio"]',
        )
        if (actionBtn != null) {
          actionBtn.focus({ preventScroll: true })
          return
        }
      }
      landFocus(root)
      return
    }
    landFocus(root)
  }, [curation, isRetired, focusTick])

  const runAction = async <T,>(
    what: string,
    action: () => Promise<T>,
    options?: {
      retiredTo?: RetiredDestination
      focusOnSuccess?: (
        result: T,
      ) =>
        | { kind: 'selector'; selectors: string[] }
        | { kind: 'chapter-index'; edKey: string; index: number }
        | { kind: 'root' }
      onSettled?: () => void
      runSlug?: string
      runFetchId?: number
    },
  ) => {
    const target = options?.runSlug ?? slug
    const runFetchId = options?.runFetchId ?? fetchIdRef.current
    if (target === undefined || busyRef.current) return
    busyRef.current = true
    setBusy(what)
    setRefusal(undefined)
    let drainAfter = true
    try {
      const result = await action()
      if (fetchIdRef.current !== runFetchId) {
        void invalidateLibraryViews()
        return
      }
      void invalidateLibraryViewsExcept(workCurationRead(target))
      const snapshot = latestCuration.current
      try {
        const next = await fetchWorkCuration(target)
        if (fetchIdRef.current !== runFetchId) return
        latestCuration.current = next
        if (options?.focusOnSuccess !== undefined) {
          postFocusRef.current = options.focusOnSuccess(result)
          setFocusTick((n) => n + 1)
        }
        // Clear open inline UI in the same synchronous commit as `writeRead` so
        // the picker never collapses before the updated rows land.
        setAskingSplit(undefined)
        setPlacingKey(undefined)
        setTargetSlug('')
        setTargetQuery('')
        setTargetOpen(false)
        setActiveTargetIndex(-1)
        writeRead(workCurationRead(target), next)
      } catch (refreshErr: unknown) {
        if (fetchIdRef.current !== runFetchId) return
        drainAfter = false
        choicesRef.current = {}
        setPendingChoices({})
        setAskingSplit(undefined)
        setPlacingKey(undefined)
        setTargetSlug('')
        setTargetQuery('')
        setTargetOpen(false)
        setActiveTargetIndex(-1)
        if (statusOf(messageOf(refreshErr)) === 404) {
          postFocusRef.current = { kind: 'root' }
          setFocusTick((n) => n + 1)
          setRetired({
            series: snapshot?.series ?? null,
            destination: options?.retiredTo,
            wasEntry: snapshot?.chapter_entry ?? true,
          })
        } else {
          setRefusal(sentenceOf(refreshErr))
        }
      }
    } catch (err: unknown) {
      if (fetchIdRef.current !== runFetchId) return
      // Drop queued picks on failure so a queued cross-group pick does not
      // immediately re-enter `runAction` and clear the refusal banner.
      drainAfter = false
      choicesRef.current = {}
      setPendingChoices({})
      setRefusal(sentenceOf(err))
    } finally {
      if (fetchIdRef.current === runFetchId) {
        busyRef.current = false
        setBusy(undefined)
        options?.onSettled?.()
        if (drainAfter) {
          drainChoices(target, runFetchId)
        }
      }
    }
  }

  const storedChoiceFor = (
    data: WorkCurationData,
    group: string,
  ):
    | {
        stored: string
        offered: { sha256: string; key: string }[]
      }
    | undefined => {
    if (group.startsWith('copies:')) {
      const key = group.slice('copies:'.length)
      const ed = data.editions.find((e) => e.key === key)
      const copies = ed?.copies ?? []
      const digests = [
        ...new Set(copies.filter((c) => c.can_pick).map((c) => c.sha256)),
      ]
      if (
        !copies.some((c) => !c.shown) ||
        (digests.length < 2 && !copies.some((c) => c.picked))
      ) {
        return undefined
      }
      return {
        offered: digests.map((sha256) => ({ sha256, key })),
        stored: copies.find((c) => c.picked)?.sha256 ?? AUTOMATIC,
      }
    }
    if (group.startsWith('set:')) {
      const key = group.slice('set:'.length)
      const inSet = data.editions.filter((e) => e.set?.key === key)
      if (inSet.length < 2) return undefined
      return {
        offered: inSet
          .filter((e) => !e.set?.chapter)
          .map((e) => ({ sha256: e.set?.sha256 ?? '', key: e.key })),
        stored: inSet.find((e) => e.set?.picked)?.set?.sha256 ?? AUTOMATIC,
      }
    }
    if (group.startsWith('chapter:')) {
      const rest = group.slice('chapter:'.length)
      const cut = rest.lastIndexOf(':')
      const edKey = rest.slice(0, cut)
      const anchorSha = rest.slice(cut + 1)
      const ed = data.editions.find((e) => e.key === edKey)
      const line = ed?.chapters?.find(
        (c) =>
          c.sha256 === anchorSha ||
          c.spares.some((s) => s.sha256 === anchorSha),
      )
      if (line === undefined) return undefined
      const pickable = [
        line.sha256,
        ...line.spares.filter((s) => s.can_pick).map((s) => s.sha256),
      ]
      const digests = [...new Set(pickable)]
      if (digests.length < 2) return undefined
      return {
        offered: digests.map((sha256) => ({ sha256, key: edKey })),
        stored: chapterPickedSha(line) ?? AUTOMATIC,
      }
    }
    return undefined
  }

  const drainChoices = (
    expectedSlug: string | undefined = slug,
    expectedFetchId: number = fetchIdRef.current,
  ) => {
    if (
      busyRef.current ||
      expectedSlug === undefined ||
      fetchIdRef.current !== expectedFetchId
    ) {
      return
    }
    const current = latestCuration.current
    if (current === undefined || current.slug !== expectedSlug) return
    for (const [group, choice] of Object.entries(choicesRef.current)) {
      const info = storedChoiceFor(current, group)
      const row = info?.offered.find((one) => one.sha256 === choice)
      if (
        info === undefined ||
        choice === info.stored ||
        (choice !== AUTOMATIC && row === undefined)
      ) {
        const { [group]: _drop, ...rest } = choicesRef.current
        choicesRef.current = rest
        setPendingChoices(rest)
        continue
      }
      choiceOutRef.current = { group, choice }
      const what =
        choice === AUTOMATIC ? `unpick:${info.stored}` : `pick:${choice}`
      void runAction(
        what,
        () =>
          choice === AUTOMATIC || row === undefined
            ? unpickCopy(info.stored)
            : pickCopy(choice, expectedSlug, row.key),
        {
          runSlug: expectedSlug,
          runFetchId: expectedFetchId,
          onSettled: () => {
            const sent = choiceOutRef.current
            choiceOutRef.current = undefined
            if (
              sent !== undefined &&
              choicesRef.current[sent.group] === sent.choice
            ) {
              const { [sent.group]: _drop, ...rest } = choicesRef.current
              choicesRef.current = rest
              setPendingChoices(rest)
            }
          },
        },
      )
      return
    }
  }

  const chooseCopy = (group: string, choice: string) => {
    const next = { ...choicesRef.current, [group]: choice }
    choicesRef.current = next
    setPendingChoices(next)
    drainChoices(slug, fetchIdRef.current)
  }

  const openSplit = (splitKey: string) => {
    if (busyRef.current) return
    setRefusal(undefined)
    setPlacingKey(undefined)
    setTargetSlug('')
    setTargetQuery('')
    setTargetOpen(false)
    setActiveTargetIndex(-1)
    setAskingSplit(splitKey)
  }

  const cancelSplit = (focusBackSelector: string) => {
    if (busyRef.current) return
    returnFocus.current = focusBackSelector
    setAskingSplit(undefined)
  }

  const renderChapterSplitConfirm = (
    label: string,
    pairId: number,
    hasSpares: boolean,
    focusBackSelector: string,
  ) => {
    const words = splitConfirmText(label, hasSpares)
    return (
      <div className="split-confirm" role="group" aria-label={words.title}>
        <p>{words.question}</p>
        <div className="split-actions">
          <HeldButton
            type="button"
            className="confirm"
            name="confirm-chapter-split"
            held={busyDrawn}
            onClick={() => {
              void runAction(
                `chapter-split:${pairId}`,
                () => splitChapterMatch(pairId),
                {
                  focusOnSuccess: (answer) => ({
                    kind: 'selector',
                    selectors: [pairId, ...answer.split].map(
                      (p) =>
                        `button[name="undo-chapter-split"][data-pair="${p}"]`,
                    ),
                  }),
                },
              )
            }}
          >
            {busyDrawn && busy === `chapter-split:${pairId}`
              ? 'Splitting…'
              : words.button}
          </HeldButton>
          <HeldButton
            type="button"
            name="cancel-chapter-split"
            held={busyDrawn}
            onClick={() => {
              cancelSplit(focusBackSelector)
            }}
          >
            Cancel
          </HeldButton>
        </div>
      </div>
    )
  }

  const renderVolumeBody = (data: WorkCurationData) => {
    const noun = data.series === null ? 'book' : 'volume'
    const marked = data.editions.flatMap((edition) => {
      const mark = markOf(edition)
      return mark === undefined ? [] : [{ edition, mark }]
    })
    const volumeEditions = data.editions.filter(
      (e): e is EditionCuration & { copies: VolumeCopyCard[] } =>
        !e.is_chapter_edition && e.copies !== undefined && e.copies.length > 0,
    )
    const sets = setsOf(data.editions)
    if (marked.length === 0 && volumeEditions.length === 0 && sets.length === 0)
      return null

    return (
      <section className="work-curation-section" aria-label="Volume editions">
        <h2>Volume copies &amp; matches</h2>
        {marked.length > 0 && (
          <ul className="mark-list">
            {marked.map(({ edition: e, mark }) => {
              const splitKey = `edition:${e.key}`
              const words = splitWords(e, data.editions, noun)
              return (
                <li key={e.key}>
                  <div className="mark">
                    <p>
                      <span className="pair">{e.key}</span> matched by content ·{' '}
                      {mark.score.toFixed(2)}
                      {mark.accepted && ' · accepted'}
                    </p>
                    <HeldButton
                      type="button"
                      name="split"
                      data-key={e.key}
                      data-pair={mark.id}
                      data-split-key={splitKey}
                      held={busyDrawn || askingSplit === splitKey}
                      onClick={() => {
                        openSplit(splitKey)
                      }}
                    >
                      Split…
                    </HeldButton>
                  </div>
                  {askingSplit === splitKey && (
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
                          held={busyDrawn}
                          onClick={() => {
                            void runAction(
                              `split:${e.key}`,
                              () => splitMatch(mark.id, data.slug, e.key),
                              {
                                focusOnSuccess: (answer) => ({
                                  kind: 'selector',
                                  selectors: answer.split.map(
                                    (p) =>
                                      `button[name="undo-split"][data-pair="${p}"]`,
                                  ),
                                }),
                              },
                            )
                          }}
                        >
                          {busyDrawn && busy === `split:${e.key}`
                            ? 'Splitting…'
                            : `Split ${words.names}`}
                        </HeldButton>
                        <HeldButton
                          type="button"
                          name="cancel-split"
                          held={busyDrawn}
                          onClick={() => {
                            cancelSplit(
                              `button[data-split-key="${CSS.escape(splitKey)}"]`,
                            )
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
          </ul>
        )}

        {volumeEditions.map((e) => {
          const sortedCopies = [...e.copies].sort(compareCopyOrder)
          const hasSpares = sortedCopies.some((c) => !c.shown)
          const distinctPickable = new Set(
            sortedCopies.filter((c) => c.can_pick).map((c) => c.sha256),
          ).size
          const offersChoice =
            hasSpares &&
            (distinctPickable > 1 || sortedCopies.some((c) => c.picked))
          const headingText = sortedCopies.every((c) => c.chapter) ? (
            <>
              Chapters in <span className="pair">{e.key}</span>
            </>
          ) : (
            <>
              Copies of <span className="pair">{e.key}</span>
            </>
          )
          const spareActionFor = (c: VolumeCopyCard) => {
            if (!c.chapter) return undefined
            const splitKey = `spare:${e.key}:${c.sha256}`
            const handTarget = c.hand_sha256 ?? c.sha256
            if (!c.can_split && !c.can_undo_hand) return undefined
            return (
              <>
                <div className="copy-action-buttons">
                  {c.can_split && c.split_pair_id !== null && (
                    <HeldButton
                      type="button"
                      name="chapter-split"
                      data-pair={c.split_pair_id}
                      data-split-key={splitKey}
                      held={busyDrawn || askingSplit === splitKey}
                      onClick={() => {
                        openSplit(splitKey)
                      }}
                    >
                      Split…
                    </HeldButton>
                  )}
                  {c.can_undo_hand && (
                    <HeldButton
                      type="button"
                      name="undo-hand"
                      data-sha={handTarget}
                      held={busyDrawn}
                      onClick={() => {
                        void runAction(
                          `undo-hand:${handTarget}`,
                          () => deleteChapterPlacement(handTarget),
                          {
                            focusOnSuccess: () => ({ kind: 'root' }),
                          },
                        )
                      }}
                    >
                      {busyDrawn && busy === `undo-hand:${handTarget}`
                        ? 'Undoing…'
                        : 'Undo'}
                    </HeldButton>
                  )}
                </div>
                {askingSplit === splitKey &&
                  c.split_pair_id !== null &&
                  renderChapterSplitConfirm(
                    c.chapter_label ?? shortName(c.path, []),
                    c.split_pair_id,
                    false,
                    `button[data-split-key="${CSS.escape(splitKey)}"]`,
                  )}
              </>
            )
          }

          const head = (
            <div className="volume-edition-head">
              <h3 className="volume-edition-title">{headingText}</h3>
              {sortedCopies.some((c) => c.shown) && (
                <Link
                  className="read-link"
                  to={readerCurationUrl(data.slug, e.key)}
                  state={readerState}
                  aria-label={`Read ${e.key}`}
                >
                  Read
                </Link>
              )}
            </div>
          )

          if (!offersChoice) {
            return (
              <div className="volume-edition" key={e.key} data-edition={e.key}>
                {head}
                <CopyList
                  legend={
                    <span className="visually-hidden">{headingText}</span>
                  }
                  assetVersions={assetVersions}
                  onInspect={setInspected}
                  rows={sortedCopies.map((c) => ({
                    path: c.path,
                    sha256: c.sha256,
                    pages: c.pages,
                    label: c.chapter_label ?? shortName(c.path, []),
                    facts: `${count(c.pages, 'page', 'pages')} · ${heightOf(c.height)} · ${
                      !c.shown
                        ? 'Spare'
                        : c.shown_by == null
                          ? 'Shown'
                          : SHOWN_WORDS[c.shown_by]
                    }`,
                    how: volumeCopyHow(c),
                    shown: hasSpares && c.shown,
                    actions: spareActionFor(c),
                  }))}
                />
              </div>
            )
          }

          const shown = sortedCopies.find((c) => c.shown)?.sha256
          const picked = sortedCopies.some((c) => c.picked)
          const seen = new Set<string>()
          const groupKey = `copies:${e.key}`
          return (
            <div className="volume-edition" key={e.key} data-edition={e.key}>
              {head}
              <CopyRadioGroup
                group={groupKey}
                legend={<span className="visually-hidden">{headingText}</span>}
                assetVersions={assetVersions}
                onInspect={setInspected}
                rows={sortedCopies.map((c) => {
                  const first = !seen.has(c.sha256)
                  seen.add(c.sha256)
                  return {
                    path: c.path,
                    sha256: c.sha256,
                    pages: c.pages,
                    label: c.chapter_label ?? shortName(c.path, []),
                    facts: `${count(c.pages, 'page', 'pages')} · ${heightOf(c.height)} · ${
                      !c.shown
                        ? 'Spare'
                        : c.shown_by == null
                          ? 'Shown'
                          : SHOWN_WORDS[c.shown_by]
                    }`,
                    how: volumeCopyHow(c),
                    shown: c.shown,
                    choice:
                      first && c.can_pick
                        ? { key: e.key, picked: c.picked }
                        : undefined,
                    actions: spareActionFor(c),
                  }
                })}
                automatic={picked ? (e.automatic ?? undefined) : shown}
                stored={sortedCopies.find((c) => c.picked)?.sha256 ?? AUTOMATIC}
                chosen={pendingChoices[groupKey]}
                onChoose={(choice) => {
                  chooseCopy(groupKey, choice)
                }}
              />
            </div>
          )
        })}

        {sets.map((s) => {
          const plain = s.editions.find((e) => e.key === s.key)
          const picked = s.editions.some((e) => e.set.picked)
          const groupKey = `set:${s.key}`
          const sortedEditions = [...s.editions].sort((a, b) =>
            compareCopyOrder(a.set, b.set),
          )
          return (
            <CopyRadioGroup
              key={s.key}
              group={groupKey}
              assetVersions={assetVersions}
              onInspect={setInspected}
              legend={
                <>
                  Copies of <span className="pair">{s.key}</span>, each an
                  edition of its own
                </>
              }
              rows={sortedEditions.map((e) => ({
                path: e.set.path,
                sha256: e.set.sha256,
                pages: e.set.pages,
                label: `${e.key} — ${shortName(e.set.path, [])}`,
                facts: (
                  <>
                    <span className="pair">{e.key}</span> ·{' '}
                    {heightOf(e.set.height)}
                  </>
                ),
                how: setHow(e.set),
                shown: e.key === s.key,
                choice: e.set.chapter
                  ? undefined
                  : { key: e.key, picked: e.set.picked },
              }))}
              automatic={
                picked ? (plain?.automatic ?? undefined) : plain?.set.sha256
              }
              stored={
                s.editions.find((e) => e.set.picked)?.set.sha256 ?? AUTOMATIC
              }
              chosen={pendingChoices[groupKey]}
              onChoose={(choice) => {
                chooseCopy(groupKey, choice)
              }}
            />
          )
        })}
      </section>
    )
  }

  const renderChapterLine = (
    data: WorkCurationData,
    ed: EditionCuration,
    ch: ChapterLine,
    index: number,
    multiEdition: boolean,
  ) => {
    const minSha = [ch.sha256, ...ch.spares.map((s) => s.sha256)].reduce(
      (best, cur) => (cur < best ? cur : best),
      ch.sha256,
    )
    const chapterKey = `${ed.key}:${minSha}`
    const splitKey = `chapter-split:${chapterKey}`
    const groupKey = `chapter:${ed.key}:${minSha}`
    const badge = placementText(ch.placement)
    const handTarget = ch.hand_sha256 ?? ch.sha256
    const distinctPickable = ch.spares.some(
      (s) => s.can_pick && s.sha256 !== ch.sha256,
    )
    const pickedSha = chapterPickedSha(ch)

    const selectable = (t: TargetVolume) =>
      !(ch.placement?.kind === 'hand' && t.slug === data.slug)
    // `target_volumes` is every single-volume work in the library, and the
    // query, the open listbox and its active option are the page's, so a key
    // typed in one row's picker draws every row. Only the row whose picker is
    // open reads the lists; the others ask whether there is a target at all,
    // which stops at the first.
    const placing = placingKey === chapterKey
    const canPlace = data.target_volumes.some(selectable)
    const selectableTargets = placing
      ? data.target_volumes.filter(selectable)
      : []
    const selectedTarget = selectableTargets.find((t) => t.slug === targetSlug)
    // Show all targets when reopening on a committed selection so the em dash
    // or middle dot in the display label does not filter out every option.
    const filteredTargets =
      !placing || selectedTarget !== undefined
        ? selectableTargets
        : filterTargetVolumes(selectableTargets, targetQuery)
    const sameSeriesTargets = filteredTargets.filter((t) => t.same_series)
    const otherSeriesTargets = filteredTargets.filter((t) => !t.same_series)
    const visibleTargets = [...sameSeriesTargets, ...otherSeriesTargets]
    const listboxId = `${targetComboboxId}-listbox`
    const sameGroupLabelId = `${targetComboboxId}-group-same`
    const otherGroupLabelId = `${targetComboboxId}-group-other`
    const activeOptionId =
      targetOpen &&
      activeTargetIndex >= 0 &&
      activeTargetIndex < visibleTargets.length
        ? `${targetComboboxId}-opt-${activeTargetIndex}`
        : undefined

    const eager = index < 12

    const openPlacementPicker = () => {
      if (busyRef.current) return
      setRefusal(undefined)
      setAskingSplit(undefined)
      setPlacingKey(chapterKey)
      setTargetSlug('')
      setTargetQuery('')
      setTargetOpen(true)
      setActiveTargetIndex(-1)
    }

    const cancelPlacement = () => {
      if (busyRef.current) return
      returnFocus.current = `button[name="put-in-volume"][data-chapter="${CSS.escape(chapterKey)}"]`
      setPlacingKey(undefined)
      setTargetSlug('')
      setTargetQuery('')
      setTargetOpen(false)
      setActiveTargetIndex(-1)
    }

    const openTargetListbox = () => {
      if (busyRef.current || targetOpen) return
      setTargetOpen(true)
      const selectedIdx =
        selectedTarget !== undefined
          ? visibleTargets.findIndex((t) => t.slug === selectedTarget.slug)
          : -1
      setActiveTargetIndex(selectedIdx)
    }

    const chooseTarget = (target: TargetVolume) => {
      setTargetSlug(target.slug)
      setTargetQuery(targetVolumeOptionLabel(target))
      setTargetOpen(false)
      setActiveTargetIndex(-1)
    }

    const renderTargetOption = (target: TargetVolume, optionIndex: number) => {
      const optionId = `${targetComboboxId}-opt-${optionIndex}`
      const isSelected = target.slug === targetSlug
      const isActive = optionIndex === activeTargetIndex
      return (
        <div
          key={target.slug}
          id={optionId}
          className="placement-option"
          role="option"
          tabIndex={-1}
          aria-selected={isSelected}
          data-active={isActive ? 'true' : undefined}
          onMouseDown={(event) => {
            // Keep focus on the combobox input so click fires before blur closes the listbox.
            event.preventDefault()
          }}
          onClick={() => {
            if (busyRef.current) return
            chooseTarget(target)
          }}
          onKeyDown={(event) => {
            if (busyRef.current) return
            if (event.key === 'Enter' || event.key === ' ') {
              event.preventDefault()
              chooseTarget(target)
              targetInputRef.current?.focus({ preventScroll: true })
            }
          }}
        >
          {targetVolumeOptionLabel(target)}
        </div>
      )
    }

    const renderChapterSpares = () => {
      if (ch.spares.length === 0) return null
      if (!distinctPickable) {
        return (
          <CopyList
            chapterCopies
            eager={eager}
            assetVersions={assetVersions}
            onInspect={setInspected}
            legend={
              <span className="visually-hidden">
                Other copies of {ch.chapter_label}
              </span>
            }
            rows={ch.spares.map((s) => ({
              sha256: s.sha256,
              path: s.path,
              pages: s.pages,
              label: ch.chapter_label,
              facts: `${count(s.pages, 'page', 'pages')} · ${heightOf(s.height)} · Spare`,
              how: spareHow(s),
              shown: false,
            }))}
          />
        )
      }

      const sortedCopies = [
        {
          path: ch.path,
          sha256: ch.sha256,
          pages: ch.pages,
          picked: ch.picked,
          canPick: true,
          shown: true,
          facts: `${count(ch.pages, 'page', 'pages')} · ${heightOf(ch.height)} · ${
            ch.shown_by == null ? 'Shown' : SHOWN_WORDS[ch.shown_by]
          }`,
          how: badge ?? 'Shown copy',
        },
        ...ch.spares.map((s) => ({
          path: s.path,
          sha256: s.sha256,
          pages: s.pages,
          picked: s.picked,
          canPick: s.can_pick,
          shown: false,
          facts: `${count(s.pages, 'page', 'pages')} · ${heightOf(s.height)} · Spare`,
          how: spareHow(s),
        })),
      ].sort(compareCopyOrder)

      const seen = new Set<string>()
      const allRows: ChoiceRow[] = sortedCopies.map((entry) => {
        const first = !seen.has(entry.sha256)
        seen.add(entry.sha256)
        return {
          path: entry.path,
          sha256: entry.sha256,
          pages: entry.pages,
          label: ch.chapter_label,
          facts: entry.facts,
          how: entry.how,
          shown: entry.shown,
          choice:
            first && entry.canPick
              ? { key: ed.key, picked: entry.picked }
              : undefined,
        }
      })

      return (
        <CopyRadioGroup
          group={groupKey}
          chapterCopies
          eager={eager}
          assetVersions={assetVersions}
          onInspect={setInspected}
          legend={
            <span className="visually-hidden">
              Copies of {ch.chapter_label}
            </span>
          }
          rows={allRows}
          automatic={undefined}
          stored={pickedSha ?? AUTOMATIC}
          chosen={pendingChoices[groupKey]}
          showAutomaticPickName={false}
          onChoose={(choice) => {
            chooseCopy(groupKey, choice)
          }}
        />
      )
    }

    return (
      <li key={groupKey} className="chapter-row">
        <div className="chapter-summary">
          <CopyThumb
            sha256={ch.sha256}
            path={ch.path}
            label={ch.chapter_label}
            pages={ch.pages}
            eager={eager}
            assetVersions={assetVersions}
            onInspect={setInspected}
          />
          <div className="chapter-details">
            <div className="chapter-head">
              <strong>{ch.chapter_label}</strong>
              {badge !== null && (
                <span
                  className="chapter-placement"
                  data-kind={ch.placement?.kind}
                >
                  {badge}
                </span>
              )}
            </div>
            {!distinctPickable && (
              <span className="chapter-path" title={ch.path}>
                {ch.path}
              </span>
            )}
            <span className="chapter-facts">
              {count(ch.pages, 'page', 'pages')} · {heightOf(ch.height)}
              {ch.shown_by !== null ? ` · ${SHOWN_WORDS[ch.shown_by]}` : ''}
            </span>
          </div>
          <div className="chapter-actions">
            <Link
              className="read-link"
              to={readerCurationUrl(data.slug, ed.key, ch.start_page)}
              state={readerState}
              aria-label={
                multiEdition
                  ? `Read ${ch.chapter_label} (${ed.key})`
                  : `Read ${ch.chapter_label}`
              }
            >
              Read
            </Link>
            {ch.can_split && ch.split_pair_id !== null && (
              <HeldButton
                type="button"
                name="chapter-split"
                data-pair={ch.split_pair_id}
                data-split-key={splitKey}
                held={busyDrawn || askingSplit === splitKey}
                onClick={() => {
                  openSplit(splitKey)
                }}
              >
                Split…
              </HeldButton>
            )}
            {ch.can_undo_hand && (
              <HeldButton
                type="button"
                name="undo-hand"
                data-sha={handTarget}
                held={busyDrawn}
                onClick={() => {
                  void runAction(
                    `undo-hand:${handTarget}`,
                    () => deleteChapterPlacement(handTarget),
                    {
                      focusOnSuccess: () => ({
                        kind: 'chapter-index',
                        edKey: ed.key,
                        index,
                      }),
                    },
                  )
                }}
              >
                {busyDrawn && busy === `undo-hand:${handTarget}`
                  ? 'Undoing…'
                  : 'Undo'}
              </HeldButton>
            )}
            {canPlace && (
              <HeldButton
                type="button"
                name="put-in-volume"
                data-chapter={chapterKey}
                held={busyDrawn || placing}
                onClick={openPlacementPicker}
              >
                Put in a volume…
              </HeldButton>
            )}
          </div>
        </div>

        {askingSplit === splitKey &&
          ch.split_pair_id !== null &&
          renderChapterSplitConfirm(
            ch.chapter_label,
            ch.split_pair_id,
            ch.spares.length > 0,
            `button[data-split-key="${CSS.escape(splitKey)}"]`,
          )}

        {placing && (
          <div
            className="placement-picker"
            role="group"
            aria-label={`Put ${ch.chapter_label} in a volume`}
          >
            <div className="placement-field">
              <label htmlFor={targetComboboxId}>Target volume</label>
              <div className="placement-combobox">
                <input
                  ref={targetInputRef}
                  id={targetComboboxId}
                  className="placement-combobox-input"
                  type="text"
                  role="combobox"
                  autoComplete="off"
                  aria-autocomplete="list"
                  aria-expanded={targetOpen}
                  aria-controls={targetOpen ? listboxId : undefined}
                  aria-activedescendant={activeOptionId}
                  placeholder="Search volumes…"
                  value={targetQuery}
                  disabled={busyDrawn}
                  onFocus={openTargetListbox}
                  onClick={openTargetListbox}
                  onBlur={() => {
                    if (busyRef.current) return
                    setTargetOpen(false)
                    setActiveTargetIndex(-1)
                  }}
                  onChange={(event) => {
                    if (busyRef.current) return
                    setTargetQuery(event.target.value)
                    setTargetSlug('')
                    setTargetOpen(true)
                    setActiveTargetIndex(-1)
                  }}
                  onKeyDown={(event) => {
                    if (busyRef.current) return
                    if (event.key === 'ArrowDown') {
                      event.preventDefault()
                      if (!targetOpen) {
                        setTargetOpen(true)
                        const selectedIdx =
                          selectedTarget !== undefined
                            ? visibleTargets.findIndex(
                                (t) => t.slug === selectedTarget.slug,
                              )
                            : -1
                        setActiveTargetIndex(
                          visibleTargets.length === 0
                            ? -1
                            : selectedIdx >= 0
                              ? selectedIdx
                              : 0,
                        )
                      } else if (visibleTargets.length === 0) {
                        setActiveTargetIndex(-1)
                      } else if (activeTargetIndex < 0) {
                        setActiveTargetIndex(0)
                      } else {
                        setActiveTargetIndex(
                          (activeTargetIndex + 1) % visibleTargets.length,
                        )
                      }
                      return
                    }
                    if (event.key === 'ArrowUp') {
                      event.preventDefault()
                      if (!targetOpen) {
                        setTargetOpen(true)
                        const selectedIdx =
                          selectedTarget !== undefined
                            ? visibleTargets.findIndex(
                                (t) => t.slug === selectedTarget.slug,
                              )
                            : -1
                        setActiveTargetIndex(
                          visibleTargets.length === 0
                            ? -1
                            : selectedIdx >= 0
                              ? selectedIdx
                              : visibleTargets.length - 1,
                        )
                      } else if (visibleTargets.length === 0) {
                        setActiveTargetIndex(-1)
                      } else if (activeTargetIndex < 0) {
                        setActiveTargetIndex(visibleTargets.length - 1)
                      } else {
                        setActiveTargetIndex(
                          (activeTargetIndex - 1 + visibleTargets.length) %
                            visibleTargets.length,
                        )
                      }
                      return
                    }
                    if (event.key === 'Home' && targetOpen) {
                      event.preventDefault()
                      setActiveTargetIndex(visibleTargets.length === 0 ? -1 : 0)
                      return
                    }
                    if (event.key === 'End' && targetOpen) {
                      event.preventDefault()
                      setActiveTargetIndex(visibleTargets.length - 1)
                      return
                    }
                    if (
                      event.key === 'Enter' &&
                      targetOpen &&
                      activeTargetIndex >= 0 &&
                      activeTargetIndex < visibleTargets.length
                    ) {
                      event.preventDefault()
                      chooseTarget(visibleTargets[activeTargetIndex])
                      return
                    }
                    if (event.key === 'Escape') {
                      event.preventDefault()
                      if (targetOpen) {
                        setTargetOpen(false)
                        setActiveTargetIndex(-1)
                      } else {
                        cancelPlacement()
                      }
                    }
                  }}
                />
                {targetOpen && (
                  <div
                    id={listboxId}
                    className="placement-listbox"
                    role="listbox"
                    aria-label="Target volume"
                  >
                    {visibleTargets.length === 0 ? (
                      <div
                        className="placement-option-empty"
                        aria-live="polite"
                      >
                        {selectableTargets.length === 0
                          ? 'No volumes available'
                          : 'No matching volumes'}
                      </div>
                    ) : (
                      <>
                        {sameSeriesTargets.length > 0 && (
                          <div role="group" aria-labelledby={sameGroupLabelId}>
                            <div
                              id={sameGroupLabelId}
                              className="placement-group-label"
                              role="presentation"
                            >
                              {data.series?.title ?? 'Same series'}
                            </div>
                            {sameSeriesTargets.map((t, i) =>
                              renderTargetOption(t, i),
                            )}
                          </div>
                        )}
                        {otherSeriesTargets.length > 0 && (
                          <div role="group" aria-labelledby={otherGroupLabelId}>
                            <div
                              id={otherGroupLabelId}
                              className="placement-group-label"
                              role="presentation"
                            >
                              Other series
                            </div>
                            {otherSeriesTargets.map((t, i) =>
                              renderTargetOption(
                                t,
                                sameSeriesTargets.length + i,
                              ),
                            )}
                          </div>
                        )}
                      </>
                    )}
                  </div>
                )}
              </div>
            </div>
            <div className="placement-actions">
              <HeldButton
                type="button"
                className="confirm"
                name="confirm-placement"
                held={busyDrawn || selectedTarget === undefined}
                onClick={() => {
                  if (busyRef.current || selectedTarget === undefined) return
                  setTargetOpen(false)
                  setActiveTargetIndex(-1)
                  void runAction(
                    `place:${handTarget}`,
                    () =>
                      putChapterPlacement(
                        handTarget,
                        selectedTarget.series,
                        selectedTarget.volume,
                      ),
                    {
                      retiredTo: {
                        slug: selectedTarget.slug,
                        label: `${selectedTarget.series_label} ${volumeTag(selectedTarget.volume)}`,
                        kind: 'moved',
                      },
                      focusOnSuccess: () => ({
                        kind: 'chapter-index',
                        edKey: ed.key,
                        index,
                      }),
                    },
                  )
                }}
              >
                {busyDrawn && busy === `place:${handTarget}`
                  ? 'Placing…'
                  : 'Put in volume'}
              </HeldButton>
              <HeldButton
                type="button"
                name="cancel-placement"
                held={busyDrawn}
                onClick={cancelPlacement}
              >
                Cancel
              </HeldButton>
            </div>
          </div>
        )}

        {renderChapterSpares()}
      </li>
    )
  }

  const renderChapterEditions = (data: WorkCurationData) => {
    const chapterEditions = data.editions.filter(
      (e): e is EditionCuration & { chapters: ChapterLine[] } =>
        e.is_chapter_edition && e.chapters !== undefined,
    )
    if (chapterEditions.length === 0) return null
    const multiEdition = chapterEditions.length > 1
    return (
      <section className="work-curation-section" aria-label="Chapter editions">
        <h2>Chapters</h2>
        {chapterEditions.map((ed) => (
          <div key={ed.key} className="chapter-edition" data-edition={ed.key}>
            <div className="chapter-edition-head">
              <h3 className="chapter-edition-title">
                {ed.label !== ed.key ? `${ed.label} (${ed.key})` : ed.key}
              </h3>
              {ed.chapters.length > 0 && (
                <Link
                  className="read-link"
                  to={readerCurationUrl(data.slug, ed.key)}
                  state={readerState}
                  aria-label={`Read ${ed.key}`}
                >
                  Read
                </Link>
              )}
            </div>
            {ed.chapters.length === 0 ? (
              <p className="work-curation-empty">
                No chapters in this edition.
              </p>
            ) : (
              <ol className="chapter-list">
                {ed.chapters.map((ch, idx) =>
                  renderChapterLine(data, ed, ch, idx, multiEdition),
                )}
              </ol>
            )}
          </div>
        ))}
      </section>
    )
  }

  const renderKeptDescription = (
    s: KeptSplit,
    data: WorkCurationData,
    allChapterPaths: string[],
  ) => {
    if (s.kind === 'volume') {
      return (
        <>
          kept apart from{' '}
          {s.from.map((label, i) => {
            const targetSlug = s.slugs[i]
            const sep = i === 0 ? '' : i === s.from.length - 1 ? ' and ' : ', '
            return (
              <Fragment key={`${targetSlug}:${label}`}>
                {sep}
                {targetSlug ? (
                  <Link to={`/works/${encodeURIComponent(targetSlug)}`}>
                    {label}
                  </Link>
                ) : (
                  label
                )}
              </Fragment>
            )
          })}
        </>
      )
    }

    const chapterName =
      s.chapterPath != null
        ? shortName(s.chapterPath, allChapterPaths)
        : (s.chapterSha256 ?? '').slice(0, 8)
    const targetSlug = s.slugs[0]
    const targetLabel = s.from[0] ?? ''

    if (s.isVolumeSide) {
      const seriesDiffers =
        targetLabel !== '' && targetLabel !== data.series?.title
      return (
        <>
          kept apart from{' '}
          {targetSlug ? (
            <Link to={`/works/${encodeURIComponent(targetSlug)}`}>
              {chapterName}
            </Link>
          ) : (
            chapterName
          )}
          {seriesDiffers ? ` (${targetLabel})` : ''}
        </>
      )
    }

    return (
      <>
        kept apart from{' '}
        {targetSlug ? (
          <Link to={`/works/${encodeURIComponent(targetSlug)}`}>
            {targetLabel}
          </Link>
        ) : (
          targetLabel
        )}{' '}
        ({chapterName})
      </>
    )
  }

  const renderKeptApart = (data: WorkCurationData) => {
    if (data.kept_apart.length === 0) return null
    const splits = bySplit(data.kept_apart)
    const allChapterPaths = data.kept_apart.flatMap((k) =>
      k.kind === 'chapter' && k.chapter_path !== null ? [k.chapter_path] : [],
    )
    return (
      <section className="work-curation-section" aria-label="Kept apart">
        <h2>Kept apart</h2>
        <ul className="kept-apart-list">
          {splits.map((s) => {
            const actionKey = `undo:${s.kind}:${s.split}`
            const rejoinSlug =
              s.kind === 'volume' || !s.isVolumeSide ? s.slugs[0] : undefined
            const retiredTo: RetiredDestination | undefined =
              rejoinSlug !== undefined && rejoinSlug !== ''
                ? {
                    slug: rejoinSlug,
                    label: s.from[0] || rejoinSlug,
                    kind: 'rejoined',
                  }
                : undefined
            return (
              <li key={`${s.kind}:${s.split}`}>
                <div className="mark">
                  <p>{renderKeptDescription(s, data, allChapterPaths)}</p>
                  <HeldButton
                    type="button"
                    name={
                      s.kind === 'volume' ? 'undo-split' : 'undo-chapter-split'
                    }
                    data-pair={s.pairs[0]}
                    held={busyDrawn}
                    onClick={() => {
                      void runAction(
                        actionKey,
                        () =>
                          s.kind === 'volume'
                            ? undoSplit(s.pairs[0])
                            : undoChapterSplit(s.pairs[0]),
                        {
                          retiredTo,
                          focusOnSuccess: () => ({
                            kind: 'selector',
                            selectors: s.pairs.map((p) =>
                              s.kind === 'volume'
                                ? `button[name="split"][data-pair="${p}"]`
                                : `button[name="chapter-split"][data-pair="${p}"]`,
                            ),
                          }),
                        },
                      )
                    }}
                  >
                    {busyDrawn && busy === actionKey ? 'Undoing…' : 'Undo'}
                  </HeldButton>
                </div>
              </li>
            )
          })}
        </ul>
      </section>
    )
  }

  const volumeHasBody =
    curation !== undefined &&
    (curation.editions.some(
      (e) =>
        markOf(e) !== undefined ||
        (!e.is_chapter_edition &&
          e.copies !== undefined &&
          e.copies.length > 0),
    ) ||
      setsOf(curation.editions).length > 0)
  const hasChapters =
    curation?.editions.some(
      (e) => e.is_chapter_edition && e.chapters !== undefined,
    ) ?? false
  const hasKept = (curation?.kept_apart.length ?? 0) > 0

  return (
    <div className="work-curation" ref={rootRef}>
      <button type="button" className="page-back" onClick={back.go}>
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M15 5l-7 7 7 7" />
        </svg>
        {back.word}
      </button>

      {curation === undefined && !isRetired && (
        <h1 className="visually-hidden">Chapters &amp; copies</h1>
      )}

      {loadError !== undefined && (
        <div className="work-curation-error">
          <p role="alert">{loadError}</p>
          {curationRead !== undefined && (
            <button
              type="button"
              onClick={() => {
                void invalidate(curationRead)
              }}
            >
              Retry
            </button>
          )}
        </div>
      )}

      {isRetired && (
        <div className="work-curation-retired" ref={retiredRef}>
          <h1>
            {retired.destination?.kind === 'moved'
              ? 'All chapters moved'
              : retired.destination?.kind === 'rejoined'
                ? retired.wasEntry
                  ? 'Chapters rejoined'
                  : 'Work rejoined'
                : retired.wasEntry
                  ? 'Entry retired'
                  : 'Work retired'}
          </h1>
          <p>
            No{' '}
            {retired.wasEntry
              ? 'chapters remain in this entry'
              : 'files remain in this work'}
            {retired.destination !== undefined && (
              <>
                .{' '}
                {retired.destination.kind === 'moved'
                  ? 'Moved to '
                  : 'Rejoined '}
                <Link
                  to={`/works/${encodeURIComponent(retired.destination.slug)}`}
                >
                  {retired.destination.label}
                </Link>
              </>
            )}
            .
          </p>
          {retired.series !== null ? (
            <p>
              <Link to={`/series/${retired.series.id}`}>
                Back to {retired.series.title}
              </Link>
            </p>
          ) : (
            retired.destination === undefined && (
              <p>
                <Link to="/">Back to library</Link>
              </p>
            )
          )}
        </div>
      )}

      {loading && <PageLoading drawn={loadingDrawn} />}

      {curation !== undefined && (
        <>
          <header className="work-curation-head">
            {curation.series !== null && (
              <p className="work-curation-series">
                <Link to={`/series/${curation.series.id}`}>
                  {curation.series.title}
                </Link>
              </p>
            )}
            <h1>{workLabel(curation)}</h1>
          </header>

          {refusal !== undefined && (
            <Refusal
              onPress={() => {
                setRefusal(undefined)
              }}
            >
              {refusal}
            </Refusal>
          )}

          {renderVolumeBody(curation)}
          {renderChapterEditions(curation)}
          {renderKeptApart(curation)}

          {!volumeHasBody && !hasChapters && !hasKept && (
            <p className="work-curation-empty">
              This work has no multiple copies, placed chapters, or split
              matches.
            </p>
          )}
        </>
      )}

      {inspected !== undefined && (
        <CopyPageInspector
          copy={inspected}
          onClose={() => {
            setInspected(undefined)
          }}
        />
      )}
    </div>
  )
}
