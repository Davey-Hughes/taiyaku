/**
 * A volume's `i` panel as drawn (O283), from `volumePanel.ts`'s state: the
 * Title form and its stamp section, custom cover controls, alignment detail,
 * and for administrators a `"Chapters & copies →"` link to `/works/:slug`.
 */
import { type ChangeEvent, type ReactNode, useRef, useState } from 'react'
import { Link } from 'react-router'
import {
  CUSTOM_COVER_ACCEPT,
  deleteEditionCover,
  deleteWorkCover,
  uploadEditionCover,
  uploadWorkCover,
} from './customCovers'
import { useGate } from './gate'
import type { AlignmentCard, EditionCard, WorkCard } from './library'
import { messageOf } from './message'
import { MetadataEditor } from './MetadataEditor'
import { type PatchResult, patchWork, type WorkEdit } from './metadata'
import { invalidateLibraryViews } from './pageReads'
import type { CoverFlags, CoverWrites, Detail, PanelState } from './volumePanel'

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
 * The open volume's panel, `state.box`: quick actions (Title form and stamp
 * section, Cover editor, alignment summary, and for administrators the link to
 * `/works/:slug`), then the screen's `foot`. One block, so that a pointer's
 * reveal can ask whether focus is in it. `id` is for a screen that draws the
 * panel away from its `i`, which then names it in `aria-controls`;
 * `onFocusCapture` and `onMouseEnter` for one that draws it outside its tile,
 * which then hears there what a tile hears of its nested panel.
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
  const showCurationLink =
    mayEdit &&
    known !== undefined &&
    !('error' in known) &&
    known.curation === true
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
        // lines, then the `/works/:slug` curation link under them, set off by
        // a rule above and below. Not one row per edition: an alignment is a
        // stored pair of any two keys (`browse::alignments_of`), not each
        // edition against the hub. A reader, sent no curation flag, keeps the
        // bare alignment detail.
        <section className="edition-group" aria-label="Editions">
          <AlignmentPanel editionCount={w.editions.length} state={known} />
          {showCurationLink && (
            <Link
              className="curation-link"
              to={`/works/${encodeURIComponent(w.slug)}`}
            >
              Chapters &amp; copies →
            </Link>
          )}
        </section>
      ) : (
        <AlignmentPanel editionCount={w.editions.length} state={known} />
      )}
      {foot}
    </div>
  )
}
