/**
 * The app's routes, and the one place `App` is mounted.
 *
 * Spec C1 §1. `react-router` is taken over a hand-rolled router because
 * scroll restoration, nested routes and navigation blocking are all things
 * this UI wants and all things that are tedious to get right twice.
 *
 * **Every route here is below `Gate.tsx`**, which `main.tsx` wraps around this
 * component — so nothing in this file has to think about a 401, and a
 * signed-out visitor never reaches any of them.
 *
 * **`key={work}` is the whole reason `App.tsx` did not have to become
 * re-entrant.** A changing key unmounts and remounts, so that file's "loads
 * exactly once" assumption stays true rather than becoming a lie maintained by
 * hand. The wasm module is a module-level ES import, so it initialises once per
 * *page* and a remount costs a sidecar fetch and a resolver construction.
 */
import {
  Activity,
  createContext,
  type ReactNode,
  useContext,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import {
  Navigate,
  Route,
  Routes,
  UNSAFE_LocationContext,
  useLocation,
  useMatch,
  useParams,
} from 'react-router'
import type { Me } from './api'
import { type Destination, useBack, useBackTracker } from './back'
import { leaveBookPreload, leaveOtherBookPreload } from './bookPreload'
import { readsSeriesUnder } from './browseModule'
import { useGate } from './gate'
import {
  BOOK_READER_PATH,
  COMIC_READER_PATH,
  ReaderDrawn,
  readerAt,
  useKeptPages,
} from './keptPage'
import { Library } from './Library.tsx'
import { Reveals } from './pageSlot'
import type { WorkDetail } from './library'
import {
  LazyAbout,
  LazyAccount,
  LazyApp,
  LazyBookReader,
  LazyConfig,
  LazyLicence,
  LazyProposals,
} from './routeChunks'
import { Search } from './Search'
import { Series } from './Series'
import {
  FirstLibraryDraw,
  InitialLibraryOrder,
  type LibraryOrder,
} from './shell'
import { Shell } from './Shell.tsx'
import { useDocumentTitle } from './title'
import type { PreparedReads } from './reads'
import { DocumentScans, type ScanFeed } from './scanFeed'
import type { DocumentPresentation } from './documentPreferences'
import { DocumentReads } from './usePage'

export interface InitialDocument {
  account: Me
  reads: PreparedReads
  scans?: ScanFeed
  presentation: DocumentPresentation
  libraryOrder?: LibraryOrder
  catalogOrigin?: string
}

const InitialCatalogOrigin = createContext<string | undefined>(undefined)

/**
 * The reader, keyed by the slug in the URL. Its exits (the top bar's button,
 * its key, and the failed load's way back) are `back.ts`'s way back, to the
 * work's series page once the reader has named it (O431), and the button and
 * the failed load name where it goes. The "Back from reading" browse
 * preference (`backFromReading`) picks the way back as the reader opens, and
 * a reader keeps the way it opened with.
 */
function Reader() {
  return (
    <ReaderRoute
      draw={(work, way) => (
        // `.reader-route` blacks out the page from the first frame (spec
        // 2026-09-17 §8.2): `App` draws nothing while its chunk loads or
        // until its load answers, so its own `.reader` root is not there for
        // `styles/reader.css`'s ground rule until then.
        <div className="reader-route">
          <LazyApp key={work} work={work} {...way} />
        </div>
      )}
    />
  )
}

/** A book, keyed by the slug in the URL, leaving as the reader leaves. */
function BookRoute() {
  return (
    <ReaderRoute
      draw={(work, way) => <LazyBookReader key={work} work={work} {...way} />}
    />
  )
}

/**
 * What a reader is handed: its way out, that way's name, whether it goes to
 * the work's series page, where to name its work's series, whether "Back
 * from reading" is "Series page", which its help says of `L`, and what it
 * calls once it has drawn its first page, when a series page put under it is
 * built (`keptPage.ts`).
 */
interface ReaderWay {
  onLeave: () => void
  leaveTo: Destination
  leavesToSeries: boolean
  onSeries: (series: WorkDetail['series']) => void
  putsSeriesUnder: boolean
  onDrawn: () => void
}

type DrawReader = (work: string, way: ReaderWay) => ReactNode

/** The reader of the slug in the URL, drawn by `draw`; the library where there is none. */
function ReaderRoute({ draw }: { draw: DrawReader }) {
  const { work } = useParams()
  if (!work) return <Navigate to="/" replace />
  return <WayOut key={work} work={work} draw={draw} />
}

/**
 * One work's reader and its way out, keyed by the slug: the series a reader
 * names is its own work's, and another work's reader starts with none
 * (O431). Until a series is named, and for a work in none, the way out is
 * `back.ts`'s rule for every other screen. Whether the series page goes under
 * the reader is the "Back from reading" browse preference (`backFromReading`)
 * as this mounts, read once, so changing the preference never changes the way
 * out's word, its step or the help's `L` row under an open reader; a change
 * made while it is open applies to the next reader (O431).
 */
function WayOut({ work, draw }: { work: string; draw: DrawReader }) {
  const [seriesPage, setSeriesPage] = useState<string>()
  const [putsUnder] = useState(readsSeriesUnder)
  const { word, phrase, go, toSeries } = useBack(seriesPage, putsUnder)
  const onDrawn = useContext(ReaderDrawn)
  return draw(work, {
    onLeave: go,
    leaveTo: { word, phrase },
    leavesToSeries: toSeries,
    onSeries: (series) =>
      setSeriesPage(series === null ? undefined : `/series/${series.id}`),
    putsSeriesUnder: putsUnder,
    onDrawn,
  })
}

/**
 * The account screen at a URL of its own — O94.
 *
 * Without a route of its own, `Account` would mount only inside `App`, behind
 * `A`: the one screen where an account changes its own password could be
 * reached only by opening a work, and not at all in a library with no work to
 * open — while `AccountPage` refuses an administrator's reset of their own
 * password and has to send them somewhere. One component draws both; here it
 * is a page in `Shell`'s `<main>` rather than an overlay over a reader.
 *
 * Sign-out is the gate's, exactly as it is for the reader's panel. The `?.` is
 * the no-gate case, which only a test mounting these routes on their own meets.
 */
function AccountScreen() {
  const gate = useGate()
  const catalogOrigin = useContext(InitialCatalogOrigin)
  useDocumentTitle('Account')
  return (
    <LazyAccount
      placement="page"
      catalogOrigin={catalogOrigin}
      onSignedOut={() => gate?.signOut()}
    />
  )
}

/** About at a URL of its own, reached from the build's label above More. */
function AboutScreen() {
  useDocumentTitle('About')
  return <LazyAbout />
}

/** The licence page, beneath About. */
function LicenceScreen() {
  useDocumentTitle('Licence')
  return <LazyLicence />
}

/**
 * Every route but the readers', at module scope: the same element on each
 * render of `AppRoutes`, so a page hidden under a reader is not rendered
 * again as the reader's entry changes.
 *
 * A screen from a chunk of its own (`routeChunks.ts`) is drawn inside
 * `Shell`, which stays the route's element as every page's is: the shell
 * stays drawn while the chunk loads, and is the one shell, its `<main>`
 * and that element's scroll with it, from page to page.
 */
const PAGE_ROUTES = (
  <Routes>
    <Route
      path="/"
      element={
        <Shell>
          <Library />
        </Shell>
      }
    />
    <Route
      path="/series/:id"
      element={
        <Shell>
          <Series />
        </Shell>
      }
    />
    {/* A redirect to the Library view's search bar, so no shell of its own. */}
    <Route path="/search" element={<Search />} />
    <Route
      path="/proposals"
      element={
        <Shell>
          <LazyProposals />
        </Shell>
      }
    />
    {/*
      A splat, because `Config` declares its own child routes from `TABS` —
      see that file's own doc comment for why the list and the routes it
      implies live together. Every other route here is a leaf.

      No admin guard, like `/proposals` above: a non-admin who types this
      reaches it and is shown the server's own 403 sentence, which is what
      `api.ts`'s `getJson` makes possible.
    */}
    <Route
      path="/config/*"
      element={
        <Shell>
          <LazyConfig />
        </Shell>
      }
    />
    {/*
      O94. Every signed-in account's rather than an administrator's, so the
      sidebar draws its link for everyone: `Account`'s own doc comment says
      no route it calls names another account. It needs no work in the
      library, which is the case the reader's panel could never reach.
    */}
    <Route
      path="/account"
      element={
        <Shell>
          <AccountScreen />
        </Shell>
      }
    />
    {/* Every account's, like `/account`: the label that leads here is drawn
      for everyone. */}
    <Route
      path="/about"
      element={
        <Shell>
          <AboutScreen />
        </Shell>
      }
    />
    <Route
      path="/about/licence"
      element={
        <Shell>
          <LicenceScreen />
        </Shell>
      }
    />
    <Route path="*" element={<Navigate to="/" replace />} />
  </Routes>
)

/** The readers' routes, drawn beside the page slot rather than in it. */
const READER_ROUTES = (
  <Routes>
    <Route path={COMIC_READER_PATH} element={<Reader />} />
    <Route path={BOOK_READER_PATH} element={<BookRoute />} />
  </Routes>
)

/**
 * The page slot, then a reader where the address is one. The page under a
 * reader stays mounted in an `Activity`, hidden, reading the location it
 * was kept at (`keptPage.ts`), so the way back shows the tree it left; a
 * new page id is a new tree. The slot comes first so that the commit
 * hiding it runs its layout cleanups, where the scroll keeper saves its
 * scroll, before the reader's nodes go in.
 */
export function AppRoutes({ initial }: { initial?: InitialDocument }) {
  useBackTracker()
  const { page, reveals, readerDrawn } = useKeptPages()
  const location = useLocation()
  const { pathname } = location
  const [first, setFirst] = useState(() =>
    pathname === '/' || initial !== undefined ? location.key : undefined,
  )
  if (first !== undefined && first !== location.key) setFirst(undefined)
  const gate = useGate()
  // A navigation or the Gate's next account must draw from the live store.
  const initialPage =
    first === location.key && gate?.who === initial?.account
      ? initial
      : undefined

  const isReader = readerAt(pathname)
  const matchedBook = useMatch(BOOK_READER_PATH)
  const bookWork = isReader ? matchedBook?.params.work : undefined
  const previousBook = useRef<string | undefined>(undefined)
  useLayoutEffect(() => {
    // A reader chunk may still be loading. Use the committed route to
    // abandon competing or departed work before a reader's passive fetch.
    if (bookWork !== undefined) leaveOtherBookPreload(bookWork)
    else if (isReader) leaveBookPreload()
    else if (previousBook.current !== undefined)
      leaveBookPreload(previousBook.current)
    previousBook.current = bookWork
  }, [bookWork, isReader])
  return (
    <>
      {page && (
        <Activity key={page.id} mode={page.hidden ? 'hidden' : 'visible'}>
          {/* The provider, not `<Routes location>`: react-router wraps the
              matches in a location of its own, as a POP, only when one is
              given, so giving it to a hidden page and not to a shown one
              would change the tree's shape and remount it. */}
          <UNSAFE_LocationContext.Provider value={page.at}>
            <Reveals.Provider value={reveals}>
              <FirstLibraryDraw
                value={
                  pathname === '/' && first === location.key && !page.hidden
                }
              >
                <DocumentReads value={initialPage?.reads}>
                  <DocumentScans value={initialPage?.scans}>
                    <InitialLibraryOrder value={initialPage?.libraryOrder}>
                      <InitialCatalogOrigin value={initialPage?.catalogOrigin}>
                        {PAGE_ROUTES}
                      </InitialCatalogOrigin>
                    </InitialLibraryOrder>
                  </DocumentScans>
                </DocumentReads>
              </FirstLibraryDraw>
            </Reveals.Provider>
          </UNSAFE_LocationContext.Provider>
        </Activity>
      )}
      {isReader && (
        <ReaderDrawn value={readerDrawn}>{READER_ROUTES}</ReaderDrawn>
      )}
    </>
  )
}
