/**
 * Every library, one row each, and the way to make another.
 *
 * **A row is a link to the library's page**, through the link on its name,
 * which the stylesheet stretches over the whole row: a row is one place to
 * go, and the name is what a screen reader reads it as.
 *
 * **Last scan is the latest of its directories'**, since a library is scanned
 * through its directories and each keeps its own, and while a scan holds any
 * of them it is that scan's step and count, from the feed (O312). The
 * passes, the fingerprint pass and the match pass, hold none, so each is a
 * line over the table, not a row's.
 *
 * **The Last scan column keeps one width.** Its heading holds, unseen, the
 * widest time a scan's end writes, and the column takes no more than that,
 * so what a cell says wraps inside it part by part. A scan's step and
 * figures change as it runs, and neither this column nor the names beside
 * it move as they do; a scanning row is held at three lines (`admin.css`),
 * so the rows below move as a scan starts and ends, not as it runs. The
 * names take the room the other columns leave, so a name breaks between its
 * words, and inside one only where that word alone is wider than the room.
 */
import { Fragment, type ReactNode, useEffect, useRef } from 'react'
import { Link } from 'react-router'
import { lastScanParts } from './config'
import { libraryPath, NEW_LIBRARY } from './configAddress'
import { ENDING_DOT } from './joiningDot'
import type { Library } from './libraries'
import { ROW_CELLS, useLineEnds } from './lineEnds'
import { PassLine } from './PassLine'
import {
  fingerprintJob,
  jobsHolding,
  matchJob,
  stepParts,
  useScanFeed,
} from './scanFeed'
import { PageHeader, PageLoading, Section } from './settingsLayout'
import { inUtc } from './utc'

export interface LibraryTableProps {
  /** `undefined` while the list has not been read, or could not be. */
  libraries: Library[] | undefined
  /**
   * What the screen says above the table: a list that could not be read, a
   * library's removal report, or an answer that came once the page it was
   * asked from had gone.
   */
  notices?: ReactNode
  /** The list's wait has held long enough to draw "Loading…" for it. */
  loadingDrawn?: boolean
  /**
   * The person was sent here by an action whose button went with the page
   * it was on, so the heading takes focus.
   */
  arrived?: boolean
}

/**
 * The widest time a Last scan cell can say, with the dot that ends it where
 * the scan's outcome follows: the server writes `YYYY-MM-DD HH:MM:SS`, and
 * eights are the UI face's widest figures.
 */
const WIDEST_TIME = `${inUtc('8888-88-88 88:88:88')}${ENDING_DOT}`

/** The parts of what a Last scan cell says, each a line may wrap after. */
const SAID_PARTS = 'td.last-scan > .scan-part'

/**
 * `parts` with a space between each, where a line may wrap, and each but
 * the last ending in its dot.
 */
function Parts({ parts }: { parts: string[] }) {
  return parts.map((part, i) => (
    // By place and words: a cell's parts are told apart by both.
    <Fragment key={`${i} ${part}`}>
      {i > 0 && ' '}
      <span className="scan-part">
        {part}
        {i < parts.length - 1 && <span className="joint">{ENDING_DOT}</span>}
      </span>
    </Fragment>
  ))
}

/** The directory of `library` scanned last, or `undefined` if none has been. */
function latestScanned(library: Library) {
  let latest: Library['dirs'][number] | undefined
  for (const root of library.dirs) {
    if (root.last_scan_at === null) continue
    // The server writes these as `YYYY-MM-DD HH:MM:SS`, which sort as text.
    if (latest?.last_scan_at == null || root.last_scan_at > latest.last_scan_at)
      latest = root
  }
  return latest
}

export function LibraryTable({
  libraries,
  notices,
  loadingDrawn = false,
  arrived = false,
}: LibraryTableProps) {
  const heading = useRef<HTMLHeadingElement>(null)
  /**
   * Which cells end a line where a row is drawn in two, and which parts of
   * a Last scan cell end one of its lines.
   */
  const cellEnds = useLineEnds<HTMLTableElement>(`${ROW_CELLS}, ${SAID_PARTS}`)
  const feed = useScanFeed()
  const pass = fingerprintJob(feed)
  const matching = matchJob(feed)
  useEffect(() => {
    if (arrived) heading.current?.focus()
  }, [arrived])
  return (
    <div className="library-table">
      <PageHeader
        title="Libraries"
        description="Each library is a name and the directories its files are in."
        titleRef={heading}
        actions={
          <span className="new-item">
            <Link to={NEW_LIBRARY}>New library</Link>
          </span>
        }
      />
      {notices}
      {pass !== undefined && <PassLine key={pass.id} job={pass} />}
      {matching !== undefined && <PassLine key={matching.id} job={matching} />}
      {libraries === undefined && <PageLoading drawn={loadingDrawn} />}
      {libraries !== undefined && (
        <Section>
          {libraries.length === 0 ? (
            <p className="empty">
              No libraries yet. A library is made with one directory, and more
              can be added on its page.
            </p>
          ) : (
            <table ref={cellEnds} className="config-table">
              <thead>
                <tr>
                  <th scope="col">Name</th>
                  <th scope="col">Directories</th>
                  <th scope="col">Works</th>
                  <th scope="col" className="last-scan">
                    Last scan
                    {/* The widest time a scan's end writes, unseen and
                        unread, is the column's width. */}
                    <span className="held-words" aria-hidden="true">
                      {WIDEST_TIME}
                    </span>
                  </th>
                </tr>
              </thead>
              <tbody>
                {libraries.map((library) => {
                  const latest = latestScanned(library)
                  const job = jobsHolding(feed, library.id)[0]
                  return (
                    // By id: a library's id is never given to a later library.
                    <tr key={library.id}>
                      <td className="lead">
                        <Link
                          className="row-link"
                          to={libraryPath(library.name)}
                        >
                          {library.name}
                        </Link>
                      </td>
                      <td>
                        {library.dirs.length}
                        <span className="cell-unit">
                          {' '}
                          {library.dirs.length === 1
                            ? 'directory'
                            : 'directories'}
                        </span>
                      </td>
                      <td>
                        {library.works}
                        <span className="cell-unit">
                          {' '}
                          {library.works === 1 ? 'work' : 'works'}
                        </span>
                      </td>
                      <td
                        className={
                          job === undefined ? 'last-scan' : 'last-scan scanning'
                        }
                      >
                        <span className="cell-label">Last scan: </span>
                        <Parts
                          parts={
                            job !== undefined
                              ? ['Scanning', ...stepParts(job)]
                              : latest === undefined
                                ? ['Never']
                                : lastScanParts(latest)
                          }
                        />
                      </td>
                    </tr>
                  )
                })}
              </tbody>
            </table>
          )}
        </Section>
      )}
    </div>
  )
}
