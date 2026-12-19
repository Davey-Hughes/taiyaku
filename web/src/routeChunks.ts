/**
 * The screens the routes draw from chunks of their own: both readers, and
 * the screens a library's first paint never draws. `Routes.tsx` keeps the
 * Library view, the series page and the shell in the entry chunk, so a tab
 * opened on the library waits on no second fetch before its first paint;
 * each screen here is fetched the first time its route draws it, and a
 * reader's sooner, as the pointer rests on a link to it or focus or a press
 * reaches one (`readerLink.ts`), or as a tab opens at its address
 * (`preloadReaderForPath`).
 *
 * `Search` stays in the entry chunk: it is a redirect to the Library view,
 * which is there already.
 */
import {
  type ComponentProps,
  type ComponentType,
  createElement,
  type ReactNode,
  useEffect,
  useState,
} from 'react'
import { matchPath } from 'react-router'
import type { About } from './About.tsx'
import type { AppProps } from './App'
import type { BookReader } from './BookReader'
import { PageNotLoaded, ReaderNotLoaded } from './ChunkFailed'
import type { DocumentStart } from './documentStart'
import { BOOK_READER_PATH, COMIC_READER_PATH } from './keptPage'
import {
  AboutGround,
  AccountGround,
  BookReaderGround,
  ComicReaderGround,
  ConfigGround,
  LicenceGround,
  ProposalsGround,
} from './routeGrounds'

/** A screen drawn from its chunk, which `load` fetches. */
export interface ChunkScreen<P> {
  (props: P): ReactNode
  /**
   * Shares the pending or fulfilled load. After a rejection, the next call
   * can attempt the import again.
   */
  load: () => Promise<ComponentType<P>>
}

/**
 * The screen `fetch` brings, drawn from its chunk: `Ground` until it lands,
 * and in the render that reaches it once it has. **Nothing here suspends:**
 * React reveals what replaces a committed Suspense fallback no sooner than
 * 300 ms after that commit (`FALLBACK_THROTTLE_MS` in react-dom), however
 * soon the chunk lands, so a reader that suspended on its chunk would open
 * that much late. A state update made as it lands is drawn at once.
 */
function chunk<P extends object>(
  fetch: () => Promise<ComponentType<P>>,
  failed: ComponentType<P>,
  Ground: ComponentType<P>,
): ChunkScreen<P> {
  let landed: ComponentType<P> | undefined
  let fetching: Promise<ComponentType<P>> | undefined
  const load = () => {
    fetching ??= fetch().then(
      (screen) => {
        landed = screen
        return screen
      },
      (error: unknown) => {
        // Forget the rejection so a failed hover does not keep the route
        // from attempting the import when it mounts.
        fetching = undefined
        throw error
      },
    )
    return fetching
  }
  const Screen = (props: P) => {
    // What this mount's own fetch brought. `landed` as well, for a chunk
    // that landed before the mount, or while a hidden `Activity` held its
    // effect back. The type goes from none to the screen (or `failed`)
    // once, and never between screens, so the screen mounts once: a reader
    // that mounted again would open its work twice.
    const [arrived, setArrived] = useState<ComponentType<P>>()
    const type = arrived ?? landed
    useEffect(() => {
      if (type) return
      // An unmounted mount's answer is dropped, so a remount under
      // `StrictMode` logs a failure once.
      let live = true
      load().then(
        (screen) => {
          if (live) setArrived(() => screen)
        },
        // A failed fetch the route made draws `failed`, which says to
        // reload (`ChunkFailed.tsx` says why), and logs why: a module that
        // throws as it is evaluated is a defect, which a reload does not
        // mend.
        (error: unknown) => {
          if (!live) return
          console.error(error)
          setArrived(() => failed)
        },
      )
      return () => {
        live = false
      }
    }, [type])
    return type ? createElement(type, props) : createElement(Ground, props)
  }
  return Object.assign(Screen, { load })
}

export const LazyApp = chunk<AppProps>(
  () => import('./App').then((module) => module.default),
  ReaderNotLoaded,
  ComicReaderGround,
)

export const LazyBookReader = chunk<ComponentProps<typeof BookReader>>(
  () => import('./BookReader').then((module) => module.BookReader),
  ReaderNotLoaded,
  BookReaderGround,
)

export const LazyConfig = chunk(
  () => import('./Config.tsx').then((module) => module.Config),
  PageNotLoaded,
  ConfigGround,
)

export const LazyProposals = chunk(
  () => import('./Proposals').then((module) => module.Proposals),
  PageNotLoaded,
  ProposalsGround,
)

export const LazyAccount = chunk(
  () => import('./Account').then((module) => module.Account),
  PageNotLoaded,
  AccountGround,
)

export const LazyAbout = chunk<NonNullable<ComponentProps<typeof About>>>(
  () => import('./About.tsx').then((module) => module.About),
  PageNotLoaded,
  AboutGround,
)

export const LazyLicence = chunk(
  () => import('./Licence').then((module) => module.Licence),
  PageNotLoaded,
  LicenceGround,
)

/** Make the matched screen available before rendering or hydrating its HTML. */
export function preloadDocumentRoute(page: DocumentStart['page']) {
  switch (page) {
    case 'proposals':
      return LazyProposals.load()
    case 'account':
      return LazyAccount.load()
    case 'about':
      return LazyAbout.load()
    case 'configLibraries':
    case 'configRules':
    case 'configUsers':
    case 'configBackup':
    case 'configSplitEditions':
      return LazyConfig.load()
  }
}

/**
 * Fetches the chunk of the reader `path` opens, where it is a reader's: a
 * link to a work calls this as the pointer rests on it or focus or a press
 * reaches it, so the click that follows finds the reader landed. The chunk
 * alone: what the reader reads is asked for only as it opens. After a
 * preload rejects, the route can attempt the import when it mounts.
 */
export function preloadReaderForPath(path: string): void {
  const reader = matchPath(COMIC_READER_PATH, path)
    ? LazyApp
    : matchPath(BOOK_READER_PATH, path)
      ? LazyBookReader
      : undefined
  reader?.load().catch(() => undefined)
}
