/**
 * The split editions screen: each edition a library shows some of the files
 * of and not all, what an account granted one of those libraries alone sees
 * of it, and where each file is held (spec §3.8).
 *
 * **What a library sees is the route's count, not one made here.** A file
 * held under directories of two libraries counts in both, so the counts are
 * the server's and the screen only puts them beside the edition's totals.
 *
 * **A directory links to its page under one library holding it**, the
 * first the edition lists (spec decision 29), whose name the address
 * carries: the route gives a directory's libraries as ids, so the name is
 * found among the edition's libraries. A directory several libraries hold
 * is one link, not one per library: links of one path to different pages
 * could not be told apart.
 */
import { useId } from 'react'
import { Link } from 'react-router'
import { dirPath } from './configAddress'
import { JOINING_DOT } from './joiningDot'
import { messageOf } from './message'
import { SPLIT_EDITIONS } from './pageReads'
import { PageHeader, PageLoading, Section } from './settingsLayout'
import type {
  MemberDirectory,
  SplitEdition,
  SplitLibrary,
  SplitMember,
} from './splitEditions'
import { usePage } from './usePage'

const pageCount = (pages: number) => (
  <>
    {pages}
    <span className="cell-unit"> {pages === 1 ? 'page' : 'pages'}</span>
  </>
)

/** What an account granted `library` alone sees of `edition`. */
function sees(library: SplitLibrary, edition: SplitEdition): string {
  const files = edition.members.length
  return library.members === files
    ? `${library.name} sees every file`
    : `${library.name} sees ${library.members} of ${files} files, ${library.pages} of ${edition.pages} pages`
}

function memberDisplayPath(member: SplitMember): string {
  const { path, root, directories } = member
  if (root === null || root === undefined) return path

  const owner = directories.find((dir) => dir.root === root)
  if (!owner?.path.startsWith('/')) return path

  const prefix = `${owner.path.replace(/\/+$/, '')}/`
  if (!path.startsWith(prefix)) return path

  // With the prefix matched, these components cover the base and suffix.
  const components = path.slice(1).split('/')
  if (components.some((part) => part === '' || part === '.' || part === '..')) {
    return path
  }
  return path.slice(prefix.length)
}

/**
 * `dir`'s path, as a link to its page under the first library the edition
 * lists that holds it. A directory none of whose libraries the edition
 * lists has no page to name, so its path is drawn alone.
 */
function DirLink({
  dir,
  edition,
}: {
  dir: MemberDirectory
  edition: SplitEdition
}) {
  const library = edition.libraries.find((one) =>
    dir.libraries.includes(one.id),
  )
  const path = <code>{dir.path}</code>
  return library === undefined ? (
    path
  ) : (
    <Link to={dirPath(library.name, dir.root)}>{path}</Link>
  )
}

export function SplitEditions() {
  const tableId = useId()
  const fileHeader = `${tableId}-file`
  const pagesHeader = `${tableId}-pages`
  const directoriesHeader = `${tableId}-directories`
  const {
    ready,
    answers: [list],
    failures: [listFailure],
    loadingDrawn,
  } = usePage<[{ editions: SplitEdition[] }]>([SPLIT_EDITIONS])
  const editions = ready ? list?.editions : undefined
  const failure = listFailure === undefined ? undefined : messageOf(listFailure)

  return (
    <section className="split-editions">
      <PageHeader
        title="Split editions"
        description={
          <>
            An edition is split when a library shows some of its files and not
            all of them. An account granted only some of those libraries sees
            only their files, with the pages renumbered. An account granted
            every library listed sees every file a directory holds, and an
            account that sees every library, as an administrator does, sees the
            whole edition.
          </>
        }
      />
      {failure !== undefined && <p role="alert">{failure}</p>}
      {editions === undefined && <PageLoading drawn={loadingDrawn} />}

      {editions !== undefined && (
        <>
          <Section>
            {editions.length === 0 ? (
              <p className="empty">No edition is split between libraries.</p>
            ) : (
              <table className="config-table">
                <thead>
                  <tr>
                    <th id={fileHeader} scope="col">
                      File
                    </th>
                    <th
                      id={pagesHeader}
                      scope="col"
                      className="split-edition-pages"
                    >
                      Pages
                    </th>
                    <th id={directoriesHeader} scope="col">
                      Directories
                    </th>
                  </tr>
                </thead>
                {editions.map((edition, index) => {
                  // A spanning rowgroup header is not exposed for each
                  // file cell by scope alone in WebKitGTK.
                  const editionHeader = `${tableId}-edition-${index}`
                  return (
                    <tbody key={`${edition.work}\n${edition.edition}`}>
                      <tr>
                        <th id={editionHeader} scope="rowgroup" colSpan={3}>
                          <h3 className="split-edition-title">
                            {edition.title}
                            {JOINING_DOT}
                            <code>{edition.edition}</code>
                          </h3>
                          <ul className="split-edition-sees">
                            {edition.libraries.map((library) => (
                              <li key={library.id}>{sees(library, edition)}</li>
                            ))}
                          </ul>
                        </th>
                      </tr>
                      {edition.members.map((member) => (
                        <tr key={member.path}>
                          <td
                            className="lead"
                            headers={`${fileHeader} ${editionHeader}`}
                          >
                            <code>{memberDisplayPath(member)}</code>
                          </td>
                          <td
                            className="split-edition-pages"
                            headers={`${pagesHeader} ${editionHeader}`}
                          >
                            {pageCount(member.pages)}
                          </td>
                          <td
                            className="wraps"
                            headers={`${directoriesHeader} ${editionHeader}`}
                          >
                            {member.directories.length > 0 && (
                              <>
                                <span className="cell-label">
                                  Directories:{' '}
                                </span>
                                <ul className="split-edition-dirs">
                                  {member.directories.map((dir) => (
                                    <li key={dir.root}>
                                      <DirLink dir={dir} edition={edition} />
                                    </li>
                                  ))}
                                </ul>
                              </>
                            )}
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  )
                })}
              </table>
            )}
          </Section>
          {editions.length > 0 && (
            <p className="split-edition-how">
              To split one, give one of its directories its own edition key (in
              the directory&rsquo;s settings, or with a rule), then scan that
              directory.
            </p>
          )}
        </>
      )}
    </section>
  )
}
