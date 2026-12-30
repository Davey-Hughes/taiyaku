/**
 * A scan's two reports, rendered whole — spec C4 §3.
 *
 * **Two sections, because the server already sends two objects.** The walk and
 * the derivation are two different passes over the library, and keeping them
 * apart is what lets this draw "what the walk found" and "what derivation made
 * of it" rather than making a reader work out which key came from which pass.
 * `finished_scan_json`'s own doc comment makes the same argument from the
 * other side.
 *
 * **Every field is drawn, including the collections that are empty this
 * time.** The route destructures both structs with no `..` so a field cannot
 * go missing on the way out; undoing that at the last step by hiding an
 * empty row would make "nothing unreadable this time" and "this field does
 * not exist in this version of the API" look identical — exactly the
 * omission C4 §3 writes rules against.
 *
 * **Except `taken_over`, drawn only when it is not zero.** Only a directory
 * inside another directory ever takes rows over (spec §4), so on every other
 * directory the row would be a zero that can never be anything else.
 *
 * **The confession comes first.** A scan that quietly ignored 40 EPUBs and
 * said "done" is the failure this project keeps writing rules against, and
 * burying it under the achievement is the readable version of the same
 * thing. So the fields naming what did *not* happen lead each section and
 * the counts of what did follow them.
 *
 * `data-field` on every row is what the test counts. A count rather than a
 * list of names: the failure being guarded is a field silently dropped, and
 * a test that enumerates the fields it expects has the same hole it is
 * checking for.
 */
import { type RefObject, useLayoutEffect, useRef } from 'react'
import type {
  Declined,
  Derived,
  KeptSeedRule,
  Orphan,
  ScanOutcome,
  Unreadable,
  Walk,
} from './config'
import { scanCancelled, scanFailed } from './config'
import { stepWord } from './scanFeed'

/** One count, with the key the test counts on; `cause` for one of Unreadable's. */
function Count({
  field,
  label,
  n,
  cause = false,
}: {
  field: string
  label: string
  n: number
  cause?: boolean
}) {
  return (
    <div
      className={cause ? 'count cause' : 'count'}
      data-field={field}
      data-zero={n === 0 ? '' : undefined}
    >
      <dt>{label}</dt>
      <dd>{n}</dd>
    </div>
  )
}

/**
 * One list of paths, drawn as its length and then its members, the length
 * in the row's number and the members in a value of their own after it, so
 * the number keeps the numbers' column and the list goes under the label.
 *
 * The length is drawn even when it is zero, which is the whole point: an
 * empty list is a fact this report is making, not a section to skip.
 */
function Paths({
  field,
  label,
  paths,
  cause = false,
}: {
  field: string
  label: string
  paths: string[]
  cause?: boolean
}) {
  return (
    <div
      className={cause ? 'paths cause' : 'paths'}
      data-field={field}
      data-zero={paths.length === 0 ? '' : undefined}
    >
      <dt>{label}</dt>
      <dd>{paths.length}</dd>
      {paths.length > 0 && (
        <dd>
          <ul>
            {paths.map((path, index) => (
              // `index` alongside `path`: `Excluder::build` can emit two
              // byte-identical complaints (two identical bad lines), and
              // `bad_exclude_patterns` is exactly the field that renders
              // through this component — a plain `key={path}` collides for
              // that case, silently dropping one row from React's own
              // reconciliation rather than the list this component drew.
              <li key={`${index}:${path}`}>
                <code>{path}</code>
              </li>
            ))}
          </ul>
        </dd>
      )}
    </div>
  )
}

/** The orphaned documents, each naming the work that absorbed its own. */
function Orphans({ orphans }: { orphans: Orphan[] }) {
  return (
    <div
      className="paths"
      data-field="orphan_documents"
      data-zero={orphans.length === 0 ? '' : undefined}
    >
      <dt>Orphaned documents</dt>
      <dd>{orphans.length}</dd>
      {orphans.length > 0 && (
        <dd>
          <ul>
            {orphans.map((orphan) => (
              <li key={orphan.path}>
                <code>{orphan.path}</code>
                {orphan.title !== null && <> — {orphan.title}</>}
                {orphan.absorbed_into !== null && (
                  <> · absorbed into {orphan.absorbed_into.title}</>
                )}
              </li>
            ))}
          </ul>
        </dd>
      )}
    </div>
  )
}

/** The documents a directory no longer keeps — declined, not orphaned. */
function Declines({ declined }: { declined: Declined[] }) {
  return (
    <div
      className="paths"
      data-field="declined_documents"
      data-zero={declined.length === 0 ? '' : undefined}
    >
      <dt>Documents this directory no longer keeps</dt>
      <dd>{declined.length}</dd>
      {declined.length > 0 && (
        <dd>
          <ul>
            {declined.map((one) => (
              <li key={one.path}>
                <code>{one.path}</code>
                {one.title !== null && <> — {one.title}</>}
              </li>
            ))}
          </ul>
        </dd>
      )}
    </div>
  )
}

/**
 * Why derivation made nothing of an entry, or of a copy's height — O90.
 *
 * **One number cannot stand for five causes**, and a bare total cannot tell
 * RAR archives from an archive of HEIC pages. Each cause is its own row
 * with its own `data-field`, drawn at zero too, for this file's rule that an
 * empty row is a fact rather than a row to skip.
 *
 * A refused format is a count per token, because one loop repacks every
 * archive of a kind. The files that are each faulty on their own are named,
 * because the person has to find them. A container holding no page images
 * is a layout rather than a fault, so it is only counted.
 */
function UnreadableCauses({ unreadable }: { unreadable: Unreadable }) {
  const formats = Object.entries(unreadable.by_format)
  // Unreadable's row, then each cause as a row of the same list a step in
  // under it, so each cause's number is in the column every number is in.
  return (
    <>
      <div
        className="count unreadable"
        data-field="unreadable"
        data-zero={unreadable.total === 0 ? '' : undefined}
      >
        <dt>Unreadable</dt>
        <dd>{unreadable.total}</dd>
      </div>
      <div
        className="paths cause"
        data-field="unreadable.by_format"
        data-zero={unreadable.refused_format === 0 ? '' : undefined}
      >
        <dt>In a format taiyaku does not read</dt>
        <dd>{unreadable.refused_format}</dd>
        {formats.length > 0 && (
          <dd>
            <ul>
              {formats.map(([format, n]) => (
                <li key={format}>
                  <code>{format}</code> {n}
                </li>
              ))}
            </ul>
          </dd>
        )}
      </div>
      <Paths
        field="unreadable.uncounted"
        label="Pages could not be counted"
        paths={unreadable.uncounted}
        cause
      />
      <Paths
        field="unreadable.vanished"
        label="Gone before they could be hashed or measured"
        paths={unreadable.vanished}
        cause
      />
      <Paths
        field="unreadable.unmeasured"
        label="Page height could not be measured"
        paths={unreadable.unmeasured}
        cause
      />
      <Count
        field="unreadable.no_pages"
        label="Holding no page images"
        n={unreadable.no_pages}
        cause
      />
    </>
  )
}

/**
 * The rule 1 the migration to the directory rule kept, as a sentence over the
 * derive's counts: a standing fact about the rules rather than a count of this
 * pass, drawn on every derive because the report is where a person looks for
 * why a book did not stand alone. It says nothing of which of it and the
 * directory rule decides where both give a book a series: the later of the
 * two does, and a drag can change which that is. A book only one of them
 * gives a series to keeps that series in either order, and the directory rule
 * gives none to a book alone in its own directory.
 */
function KeptSeedLine({ kept }: { kept: KeptSeedRule }) {
  const off = kept.enabled ? '' : ' It is off.'
  return (
    <p className="kept-seed">
      {`Rule ${kept.position}, “${kept.name}”, is your own version of the seeded rule that took the series from the first directory under the root, so it is kept.${off}`}
    </p>
  )
}

/**
 * The heading level of a report's two section headings. A report is drawn
 * beneath whatever heading holds it, and its caller says which level that
 * leaves.
 */
export type ReportLevel = 3 | 4 | 5 | 6

/** The section heading at `level`, drawn by its class and not by its tag. */
function ReportHeading({
  level,
  children,
}: {
  level: ReportLevel
  children: string
}) {
  const Tag = `h${level}` as 'h3'
  return <Tag className="report-heading">{children}</Tag>
}

function WalkSection({ walk, level }: { walk: Walk; level: ReportLevel }) {
  return (
    <section className="walk">
      <ReportHeading level={level}>What the walk found</ReportHeading>
      {walk.refused !== null && (
        <p role="alert" className="refused">
          This scan was refused and nothing was applied: {walk.refused}
        </p>
      )}
      <dl>
        <Paths
          field="unreadable_dirs"
          label="Paths it could not read"
          paths={walk.unreadable_dirs}
        />
        <Paths
          field="excluded_dirs"
          label="Directories excluded"
          paths={walk.excluded_dirs}
        />
        <Paths
          field="bad_exclude_patterns"
          label="Unusable exclude patterns"
          paths={walk.bad_exclude_patterns}
        />
        <Count
          field="excluded_files"
          label="Files excluded"
          n={walk.excluded_files}
        />
        <Count
          field="forgotten_by_exclusion"
          label="Forgotten because excluded"
          n={walk.forgotten_by_exclusion}
        />
        <div
          className="count"
          data-field="refused"
          data-zero={walk.refused === null ? '' : undefined}
        >
          <dt>Refused</dt>
          <dd>{walk.refused === null ? 'no' : 'yes'}</dd>
        </div>
        <Count field="dirs" label="Directories walked" n={walk.dirs} />
        <Count field="files" label="Files" n={walk.files} />
        <Count field="added" label="Added" n={walk.added} />
        <Count field="updated" label="Updated" n={walk.updated} />
        <Count field="gone" label="Gone" n={walk.gone} />
        {walk.taken_over !== 0 && (
          <Count field="taken_over" label="Taken over" n={walk.taken_over} />
        )}
        <div className="count" data-field="root">
          <dt>Directory</dt>
          <dd>
            <code>{walk.root}</code>
          </dd>
        </div>
      </dl>
    </section>
  )
}

/**
 * Sets the columns of the scan report holding `section`, as
 * `--report-column` on its `.scan-report`: as wide as its widest row with
 * its label on one line beside its number (`admin.css`). Each section's
 * list is copied out of the flow and laid out as one column at its
 * max-content width, without the rows and lists of paths, which break
 * anywhere and would ask for the whole page. Again once the faces have
 * loaded, as a fallback face is wider. A `DeriveSection` in no scan report
 * sets nothing.
 */
function useReportColumn(
  section: RefObject<HTMLElement | null>,
  drawn: Derived,
) {
  // biome-ignore lint/correctness/useExhaustiveDependencies: `drawn` is the trigger: new figures are new widths.
  useLayoutEffect(() => {
    const report = section.current?.closest<HTMLElement>('.scan-report')
    if (report == null) return
    let live = true
    const measure = () => {
      if (!live) return
      let widest = 0
      for (const one of report.querySelectorAll<HTMLElement>(
        ':scope > section',
      )) {
        const copy = one.cloneNode(true) as HTMLElement
        copy.dataset.measure = ''
        copy.setAttribute('aria-hidden', 'true')
        for (const away of copy.querySelectorAll(
          '.report-heading, [role="alert"], [data-field="root"], [data-field] > dd + dd',
        )) {
          away.remove()
        }
        report.append(copy)
        const list = copy.querySelector(':scope > dl')
        widest = Math.max(widest, list?.getBoundingClientRect().width ?? 0)
        copy.remove()
      }
      if (widest > 0) {
        report.style.setProperty('--report-column', `${Math.ceil(widest)}px`)
      }
    }
    measure()
    void document.fonts?.ready.then(measure)
    return () => {
      live = false
    }
  }, [section, drawn])
}

/**
 * What derivation made of a pass, on its own.
 *
 * **Exported, because a root removal re-derives too.** `RemovalAnswer` carries
 * a whole `DeriveReport`, and `RemoveRoot` rendering only its three counts
 * would mean nothing a removal's re-derive found ever reached a caller. One
 * component for every caller, rather than a second rendering of its fields
 * that could drift from this one.
 */
export function DeriveSection({
  derive,
  level = 3,
}: {
  derive: Derived
  level?: ReportLevel
}) {
  const own = useRef<HTMLElement>(null)
  useReportColumn(own, derive)
  return (
    <section className="derived" ref={own}>
      <ReportHeading level={level}>
        What derivation made of every library
      </ReportHeading>
      {derive.kept_seed_rule !== null && (
        <KeptSeedLine kept={derive.kept_seed_rule} />
      )}
      <dl>
        {/* What it did not do, first. */}
        <UnreadableCauses unreadable={derive.unreadable} />
        <Count field="suppressed" label="Suppressed" n={derive.suppressed} />
        <Count
          field="unrecognised_kinds"
          label="Unrecognised kinds"
          n={derive.unrecognised_kinds}
        />
        <Count
          field="chapters_by_pages"
          label="Chapters placed in a volume by their pages"
          n={derive.chapters_by_pages}
        />
        <Count
          field="chapters_by_hand"
          label="Chapters placed in a volume by hand"
          n={derive.chapters_by_hand}
        />
        <Count
          field="chapters_by_name"
          label="Chapters joined to their volume by name"
          n={derive.chapters_by_name}
        />
        <Count
          field="chapters_in_entries"
          label="Chapters left in their series' chapter entry"
          n={derive.chapters_in_entries}
        />
        <Count
          field="between_volumes"
          label="Extras and ranges listed between volumes"
          n={derive.between_volumes}
        />
        <Paths
          field="folded_series"
          label="Chapter series read as their volumes' series"
          paths={derive.folded_series}
        />
        <Paths
          field="split_series"
          label="Titles split into runs"
          paths={derive.split_series}
        />
        <Count
          field="titletree_thumbnails"
          label="Cover thumbnail(s) left unread"
          n={derive.titletree_thumbnails}
        />
        <Count
          field="lost_positions"
          label="Reading positions lost"
          n={derive.lost_positions}
        />
        <Count
          field="discarded_rows"
          label="Rows discarded"
          n={derive.discarded_rows}
        />
        <Count
          field="uncarried_alignments"
          label="Alignments not carried"
          n={derive.uncarried_alignments}
        />
        <Count
          field="unwritten_alignments"
          label="Alignments not written for volumes joined by content"
          n={derive.unwritten_alignments}
        />
        <Count
          field="series_holding_no_work"
          label="Series holding no work"
          n={derive.series_holding_no_work}
        />
        <Count
          field="marked_missing"
          label="Works marked missing"
          n={derive.marked_missing}
        />
        <Count
          field="root_removed_mid_derive"
          label="Members whose directory was removed mid-derive"
          n={derive.root_removed_mid_derive}
        />
        <Count
          field="moved_truth_collisions"
          label="Truth-page collisions"
          n={derive.moved_truth_collisions}
        />
        <Count
          field="unmoved_editions"
          label="Editions whose move was refused"
          n={derive.unmoved_editions}
        />
        <Count
          field="unretired_editions"
          label="Editions left standing though they hold a spare"
          n={derive.unretired_editions}
        />
        <Count
          field="dropped_page_flags"
          label="Page flags dropped with the copy they marked"
          n={derive.dropped_page_flags}
        />
        <Count
          field="dropped_alignments"
          label="Alignments dropped where no pair matches the copies shown"
          n={derive.dropped_alignments}
        />
        <Paths
          field="unfoldable"
          label="Could not fold"
          paths={derive.unfoldable}
        />
        <Paths
          field="unreadable_hand"
          label="Unreadable documents"
          paths={derive.unreadable_hand}
        />
        <Paths
          field="unwritable_documents"
          label="Documents it could not write"
          paths={derive.unwritable_documents}
        />
        <Paths
          field="stale_documents"
          label="Stale documents"
          paths={derive.stale_documents}
        />
        <Orphans orphans={derive.orphan_documents} />
        <Declines declined={derive.declined_documents} />

        {/* Then what it did. */}
        <Count field="series" label="Series" n={derive.series} />
        <Count field="works" label="Works" n={derive.works} />
        <Count field="editions" label="Editions" n={derive.editions} />
        <Count field="members" label="Members" n={derive.members} />
        <Count field="merged" label="Merged" n={derive.merged} />
        <Count field="spares" label="Spare copies" n={derive.spares} />
        <Count
          field="copy_editions"
          label="Copies shown as editions of their own"
          n={derive.copy_editions}
        />
        <Count
          field="ranged"
          label="Books named by a range of volumes"
          n={derive.ranged}
        />
        <Count field="issues" label="Comic issues" n={derive.issues} />
        <Count
          field="retired_editions"
          label="Editions retired, each file a spare, shown elsewhere or gone"
          n={derive.retired_editions}
        />
        <Count
          field="joined"
          label="Volumes joined by content"
          n={derive.joined}
        />
        <Count
          field="followed"
          label="Works moved with their directory"
          n={derive.followed}
        />
        <Count field="rekeyed" label="Rekeyed" n={derive.rekeyed} />
        <Count
          field="kept_editions"
          label="Editions kept"
          n={derive.kept_editions}
        />
        <Count
          field="emptied_works"
          label="Works emptied"
          n={derive.emptied_works}
        />
        <Count
          field="moved_editions"
          label="Editions moved to the work holding their file"
          n={derive.moved_editions}
        />
        <Count
          field="unfolded_works"
          label="Works unfolded"
          n={derive.unfolded_works}
        />
        <Count
          field="found_again"
          label="Missing works found again"
          n={derive.found_again}
        />
        <Count
          field="repaired_documents"
          label="Documents repaired"
          n={derive.repaired_documents}
        />
        <Count
          field="moved_positions"
          label="Reading positions moved"
          n={derive.moved_positions}
        />
        <Count field="moved_notes" label="Notes moved" n={derive.moved_notes} />
        <Count
          field="waiting_rows"
          label="Reading positions and notes left waiting"
          n={derive.waiting_rows}
        />
        <Count
          field="read_through"
          label="Volumes counted as read"
          n={derive.read_through}
        />
        <Count
          field="dropped_notes"
          label="Identical notes dropped"
          n={derive.dropped_notes}
        />
        <Count
          field="moved_truth_pages"
          label="Truth pages moved"
          n={derive.moved_truth_pages}
        />
        <Count field="raised" label="Proposals raised" n={derive.raised} />
      </dl>
    </section>
  )
}

export function ScanReport({
  outcome,
  level = 3,
}: {
  outcome: ScanOutcome
  level?: ReportLevel
}) {
  if (scanFailed(outcome)) {
    return (
      <div className="scan-report">
        <p role="alert">{outcome.error}</p>
      </div>
    )
  }
  // Not an alert: Cancel is the administrator's own act, not a fault.
  if (scanCancelled(outcome)) {
    return (
      <div className="scan-report">
        <p>{`Cancelled while ${stepWord(outcome.cancelled.step).toLowerCase()}`}</p>
      </div>
    )
  }
  return (
    <div className="scan-report">
      <WalkSection walk={outcome.scan} level={level} />
      <DeriveSection derive={outcome.derive} level={level} />
    </div>
  )
}
