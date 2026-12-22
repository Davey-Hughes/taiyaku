/**
 * The persistent navigation — spec C1 §2, and the sidebar spec's §1: the
 * "Libraries" heading, a link to every library, over the account's
 * arrangement of its libraries (the library groups spec's "Sidebar",
 * `docs/superpowers/specs/2026-12-18-library-groups-design.md`). The
 * column's foot (the build's label, More in `AccountMenu.tsx`, and the theme
 * switch) is `Shell.tsx`'s.
 *
 * **The list is every account's** (spec F §3): the libraries
 * `/api/library/status` answers for it, each linking to its own page,
 * `/?library=N`, in the order and groups of the status's `arrangement`
 * (`arrangement.ts`'s `sidebarRows`). The server lists only the libraries an
 * account may read, so this draws whatever it is handed and asks nothing
 * about who is looking. **The heading is drawn with no library too**: `/` is
 * where an account with none is told so (O220), and the heading is its way
 * there.
 *
 * **A group is a heading drawn as the Libraries heading is**: its name links
 * to its page, `/?group=G`, and the rule after the name is the button that
 * collapses it. A collapsed group draws none of its libraries and nothing
 * else marks it (the owner turned down an arrow, a dashed rule and a count).
 * Which groups are collapsed is this browser's, per account
 * (`sidebarGroups.ts`). A library in no group drawn after a group has a rule
 * above it, so it does not read as the group's last library.
 *
 * **The screen you are on is marked `aria-current="page"`**, which
 * `shell.css` draws in the accent (spec 2026-09-17 §7.1), and marked here by
 * path and query, because `NavLink` compares the path and not the query: it
 * would mark the heading on every library's page. So `/` marks the heading,
 * `/?library=N` marks that library's entry and `/?group=G` that group's
 * name, and not the heading, and a series page, whose path is not `/`,
 * marks none. Nor does an address `library.ts`'s `narrowParam` refuses,
 * which names no library and no group to mark. A
 * collapsed group holding the library shown has its name marked
 * `aria-current="location"`, drawn in the accent too, so the reader can see
 * where they are.
 *
 * **Beside the Library view, a library's or a group's link keeps its chip
 * and sort** (spec `2026-10-28-loading-library-design.md` §5.1): the link is
 * a push to that page, which would otherwise open at All and Title, so a
 * switch would drop what the reader chose. Nothing else is carried: a query
 * belongs to the library searched. The heading opens the defaults.
 *
 * **Every link lands at the top**, the view already drawn included (spec
 * `2026-10-28-loading-library-design.md` §1 and §5.2). A link to the address
 * shown is a replace, so a click adds no entry for Back, and the scroll keeper
 * leaves a replace's scroll where it is, as a chip's press needs; so each link
 * marks its navigation `TO_TOP`.
 */
import { Link, useLocation, useSearchParams } from 'react-router'
import { type ArrangementItem, sidebarRows } from './arrangement'
import { useGate } from './gate'
import {
  type LibraryEntry,
  type Narrow,
  narrowParam,
  sameNarrow,
  type View,
  viewIn,
  withView,
} from './library'
import type { LibraryClick } from './libraryLinks'
import { TO_TOP } from './scrollKeeper'
import { useCollapsedGroups } from './sidebarGroups'

export interface SidebarProps {
  libraries: LibraryEntry[]
  arrangement?: ArrangementItem[]
  onLibraryClick?: LibraryClick
  waitingFor?: string
}

export function Sidebar({
  libraries,
  arrangement,
  onLibraryClick,
  waitingFor,
}: SidebarProps) {
  const { pathname } = useLocation()
  const [params] = useSearchParams()
  const [collapsed, toggle] = useCollapsedGroups(useGate()?.who.user_id)
  // `/?library=N` is a library's page and `/?group=G` a group's; the
  // heading is current only on `/` with neither named.
  const shown = pathname === '/' ? narrowParam(params) : undefined
  const isShown = (narrow: Narrow) =>
    shown !== undefined && shown !== 'invalid' && sameNarrow(shown, narrow)
  const view: View =
    pathname === '/' ? viewIn(params) : { chip: 'all', sort: 'title' }
  /** Library or group `id`'s page, at the Library view's chip and sort. */
  const pageOf = (key: 'library' | 'group', id: number) =>
    `/?${withView(new URLSearchParams({ [key]: String(id) }), view)}`
  const link = (
    to: string,
    label: string,
    current: 'page' | 'location' | undefined,
  ) => (
    <Link
      to={to}
      state={TO_TOP}
      aria-current={current}
      aria-busy={waitingFor === to || undefined}
      onClick={(event) => onLibraryClick?.(event, to)}
    >
      {label}
    </Link>
  )
  const libraryItem = (library: LibraryEntry, afterGroup = false) => (
    <li
      key={`library-${library.id}`}
      className={afterGroup ? 'after-group' : undefined}
    >
      {link(
        pageOf('library', library.id),
        library.name,
        isShown({ library: library.id }) ? 'page' : undefined,
      )}
    </li>
  )
  const rows = sidebarRows(libraries, arrangement)
  return (
    <nav className="sidebar" aria-label="Library">
      <h2 className="sidebar-heading">
        <Link
          to="/"
          state={TO_TOP}
          aria-busy={waitingFor === '/' || undefined}
          onClick={(event) => onLibraryClick?.(event, '/')}
          aria-current={
            pathname === '/' && shown === undefined ? 'page' : undefined
          }
        >
          Libraries
        </Link>
      </h2>
      {rows.length > 0 && (
        <ul className="sidebar-libraries">
          {rows.map((row) => {
            if (row.kind === 'library')
              return libraryItem(row.library, row.afterGroup)
            const closed = collapsed.has(row.id)
            const list = `sidebar-group-${row.id}`
            const holdsShown = row.libraries.some((library) =>
              isShown({ library: library.id }),
            )
            const current = isShown({ group: row.id })
              ? 'page'
              : closed && holdsShown
                ? 'location'
                : undefined
            return (
              <li key={`group-${row.id}`} className="sidebar-group">
                {/* Named for the group alone: its content would add the
                    button's name to the link's. */}
                <h3 className="sidebar-heading" aria-label={row.name}>
                  {link(pageOf('group', row.id), row.name, current)}
                  <button
                    type="button"
                    className="group-collapse"
                    aria-label={`${row.name} libraries`}
                    aria-expanded={!closed}
                    aria-controls={list}
                    title={`${closed ? 'Show' : 'Hide'} ${row.name}`}
                    onClick={() => toggle(row.id)}
                  />
                </h3>
                {!closed && (
                  <ul id={list} className="sidebar-libraries">
                    {row.libraries.map((library) => libraryItem(library))}
                  </ul>
                )}
              </li>
            )
          })}
        </ul>
      )}
    </nav>
  )
}
