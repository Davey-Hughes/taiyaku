/**
 * `/about/licence`: taiyaku's licence, then each font's, then hayro's and
 * the two works it carries, then dav1d's and libarchive's, every one above
 * its full text, as `licenceTexts.ts` bundles them from their files, under
 * a list of contents that links to each.
 *
 * **The texts arrive by `import()`**, so they are a chunk this page loads
 * and the entry chunk every page loads does not carry them. Until the chunk
 * arrives the page draws only its way up and its title, and "Loading…" once
 * the wait has held (`useDrawnWait`), as a page waiting on its reads does; a
 * chunk that fails to load is said in an alert, as About says a failed
 * request, but in a fixed sentence (the effect below says why). The texts
 * once loaded are kept for the tab (`loaded`), so a return to the page draws
 * them in its first render.
 *
 * **The contents are drawn with the licences, not before them.** Drawn
 * while the chunk loads they would move nothing, since the licences come in
 * below them, but a chunk that fails would leave them leading to sections
 * that are never drawn.
 *
 * **Each contents link is a plain `<a>` to its licence's fragment**, which
 * the router leaves to the browser: following it scrolls the licence's
 * heading to the top of the view and focuses it, and the fragment stays in
 * the address to be shared. **Where the browser cannot put the view where
 * the address says, the page does**: on a load with a fragment, whose
 * licence is not drawn until the texts arrive, and on Back and Forward (the
 * effect below says why).
 *
 * **Each licence has "Back to top" twice**: on its heading's line, where a
 * contents link lands, and at its box's foot, for the end of a long text.
 * Each is a link to the page's own address with no fragment, so a reload of
 * the address it leaves lands at the top rather than back on the licence it
 * was pressed from. The router moves neither the view nor focus when it
 * follows a link, so the page puts its top in view and focus on its title
 * itself.
 *
 * Each text is drawn as written, its line breaks and indents kept, and wraps
 * where the page is narrower than its lines rather than widening the page.
 */
import {
  type MouseEvent,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import {
  type Location,
  Link,
  type To,
  useLocation,
  useNavigationType,
} from 'react-router'
import { useDrawnWait } from './hooks'
import { PageHeader, PageLoading, Section } from './settingsLayout'
import {
  FONT_LICENCE,
  FONTS_FRAGMENT,
  TAIYAKU_FRAGMENT,
  TAIYAKU_LICENCE,
} from './spdx'

type Texts = typeof import('./licenceTexts')

/**
 * The texts, once their chunk has loaded. Module-level, as the read store
 * is, so that a return to the page within this tab draws them at once
 * rather than waiting on an `import()` that has nothing left to fetch.
 */
let loaded: Texts | undefined

const OFL = `the SIL Open Font License, version 1.1 (${FONT_LICENCE})`

/** The licence of dav1d and libarchive. */
const BSD_2 = 'BSD-2-Clause'

/**
 * hayro's licence, an expression rather than one licence: its crates are
 * offered under either, and the page draws the MIT text, the one taiyaku
 * takes them under. Not in `spdx.ts`, since About does not name it.
 */
const HAYRO_LICENCE = 'MIT OR Apache-2.0'

/** The licence of the Foxit fonts and the Adobe CMaps hayro carries. */
const BSD_3 = 'BSD-3-Clause'

/**
 * The licensed works, in the order the page draws them. `id` is the
 * section heading's, and so the fragment that leads to it: written here
 * rather than made per mount, so a link to a licence says the same on every
 * load. libarchive's long text comes last: a contents link lands a heading
 * at the top of the view only if enough of the page follows it.
 */
const WORKS: readonly {
  id: string
  name: string
  licence: string
  terms: string
  text: keyof Texts
}[] = [
  {
    id: TAIYAKU_FRAGMENT,
    name: 'taiyaku',
    licence: TAIYAKU_LICENCE,
    terms: `taiyaku is licensed under the GNU General Public License, version 3 or any later version (${TAIYAKU_LICENCE}).`,
    text: 'taiyaku',
  },
  {
    id: FONTS_FRAGMENT,
    name: 'Shippori Mincho B1',
    licence: FONT_LICENCE,
    terms: `The face titles are set in, licensed under ${OFL}.`,
    text: 'shipporiMincho',
  },
  {
    id: 'zen-kaku-gothic-new',
    name: 'Zen Kaku Gothic New',
    licence: FONT_LICENCE,
    terms: `The face the interface is set in, licensed under ${OFL}.`,
    text: 'zenKakuGothicNew',
  },
  {
    id: 'taiyaku-marks',
    name: 'taiyaku marks',
    licence: FONT_LICENCE,
    terms: `Seven characters cut from Zen Kaku Gothic New, licensed under ${OFL}.`,
    text: 'marks',
  },
  {
    id: 'literata',
    name: 'Literata',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'literata',
  },
  {
    id: 'eb-garamond',
    name: 'EB Garamond',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'ebGaramond',
  },
  {
    id: 'libre-baskerville',
    name: 'Libre Baskerville',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'libreBaskerville',
  },
  {
    id: 'lora',
    name: 'Lora',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'lora',
  },
  {
    id: 'source-serif-4',
    name: 'Source Serif 4',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'sourceSerif4',
  },
  {
    id: 'inter',
    name: 'Inter',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'inter',
  },
  {
    id: 'dm-sans',
    name: 'DM Sans',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'dmSans',
  },
  {
    id: 'atkinson-hyperlegible',
    name: 'Atkinson Hyperlegible',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'atkinsonHyperlegible',
  },
  {
    id: 'jetbrains-mono',
    name: 'JetBrains Mono',
    licence: FONT_LICENCE,
    terms: `A face offered by the book reader, licensed under ${OFL}.`,
    text: 'jetbrainsMono',
  },
  {
    id: 'hayro',
    name: 'hayro',
    licence: HAYRO_LICENCE,
    terms: `The library that draws PDF pages in a build with PDF support (the container image is one), licensed under the MIT License or the Apache License, version 2.0, at the licensee's option (${HAYRO_LICENCE}); taiyaku takes it under the MIT License, whose text this is.`,
    text: 'hayro',
  },
  {
    id: 'foxit-fonts',
    name: 'Foxit fonts',
    licence: BSD_3,
    terms: `The faces hayro draws a PDF's standard fonts in when the PDF does not carry them, in a build with PDF support, taken from PDFium and licensed under the BSD 3-Clause License (${BSD_3}).`,
    text: 'foxitFonts',
  },
  {
    id: 'adobe-cmaps',
    name: 'Adobe CMaps',
    licence: BSD_3,
    terms: `The character maps hayro reads a PDF's Chinese, Japanese and Korean text through, in a build with PDF support, licensed under the BSD 3-Clause License (${BSD_3}).`,
    text: 'adobeCmaps',
  },
  {
    id: 'dav1d',
    name: 'dav1d',
    licence: BSD_2,
    terms: `The library used to decode AVIF custom covers in a build with AVIF support (the container image is one), licensed under the BSD 2-Clause License (${BSD_2}).`,
    text: 'dav1d',
  },
  {
    id: 'libarchive',
    name: 'libarchive',
    licence: BSD_2,
    terms: `The library that reads RAR archives in a build with RAR support (the container image is one), licensed under the BSD 2-Clause License (${BSD_2}), with the exceptions its notice lists.`,
    text: 'libarchive',
  },
]

/**
 * The way back to the page's top: a link to `to`; `onClick` puts the view
 * and focus at the top. The arrow is drawn for the eye; a screen reader
 * reads the link by its words.
 */
function ToTop({
  to,
  onClick,
}: {
  to: To
  onClick: (event: MouseEvent<HTMLAnchorElement>) => void
}) {
  return (
    <Link className="to-top" to={to} onClick={onClick}>
      <span aria-hidden="true">↑ </span>Back to top
    </Link>
  )
}

/**
 * One licensed work: its name, its licence, that licence's full text, and
 * the way back to the page's top, `top`, which `onTop` follows, on the
 * heading's line and at the box's foot. Its heading carries the work's
 * fragment, so it takes the focus a link to it gives (`Section`'s
 * `titleId`); the way back sits beside it, not in it, so the heading keeps
 * its own words.
 */
function Licensed({
  id,
  name,
  terms,
  text,
  top,
  onTop,
}: {
  id: string
  name: string
  terms: string
  text: string
  top: To
  onTop: (event: MouseEvent<HTMLAnchorElement>) => void
}) {
  return (
    <Section
      level={2}
      title={name}
      titleId={id}
      actions={<ToTop to={top} onClick={onTop} />}
    >
      <p>{terms}</p>
      <pre className="licence-text">{text}</pre>
      <p className="licence-foot">
        <ToTop to={top} onClick={onTop} />
      </p>
    </Section>
  )
}

export function Licence() {
  const [texts, setTexts] = useState<Texts | undefined>(loaded)
  const [failure, setFailure] = useState<string | undefined>()
  const loadingDrawn = useDrawnWait(
    texts === undefined && failure === undefined,
  )
  const location = useLocation()
  const navigation = useNavigationType()
  const page = useRef<HTMLElement>(null)
  const title = useRef<HTMLHeadingElement>(null)
  /** How many times the history has moved while the page is drawn. */
  const [pops, setPops] = useState(0)
  /**
   * The location, and the count of the history's moves, the view was last
   * put in place for, once the licences were drawn.
   */
  const placed = useRef<{ location: Location; pops: number } | undefined>(
    undefined,
  )

  // No `cancelled` flag: there is at most one load per mount and nothing to
  // order, and React drops a state update made after unmount. The texts are
  // kept even so, for the next visit.
  //
  // A chunk that does not arrive is refused in the browser's own words,
  // which name the chunk's address and nothing a person can do; reloading
  // is what they can do, so the page says that instead.
  //
  // The texts may have come since this mount rendered without them: an
  // earlier visit's import can land between a transition's commit and its
  // effects, which run in a later task. Taken from `loaded`, they are drawn
  // rather than waited on for good.
  useEffect(() => {
    if (loaded !== undefined) {
      setTexts(loaded)
      return
    }
    import('./licenceTexts').then(
      (chunk) => {
        loaded = chunk
        setTexts(chunk)
      },
      () => {
        setFailure(
          'The licence texts were not loaded; reload the page to try again.',
        )
      },
    )
  }, [])

  // The browser's own scroll restoration is off for the page's entries: on
  // Back and Forward it would put a scroll back after the effect below has
  // put the view in place. The setting is an entry's, and an entry made from
  // the current one, for a fragment or by a link's push, starts with it. So
  // it is turned off when the page arrives, which every fragment followed
  // here inherits, and back on when the page goes, for the entry the app has
  // moved to, which a link's push would otherwise have left off.
  useEffect(() => {
    history.scrollRestoration = 'manual'
    return () => {
      history.scrollRestoration = 'auto'
    }
  }, [])

  // Counts the history's moves, for the effect below, which says why. The
  // new count must not be drawn beside the location the history has left,
  // which the effect would land, and two things keep it apart. This listener
  // is added from a passive effect, after the layout effect `BrowserRouter`
  // listens from, so the router hears each `popstate` first. And React 19
  // draws a transition begun in a `popstate`, as the router's update is,
  // at the microtask checkpoint after the router's listener, before this
  // one runs; an ordinary transition would wait behind this listener's
  // urgent update. "Back under React's own scheduler" in
  // `Shell.browser.test.tsx` checks the order.
  useEffect(() => {
    const popped = () => {
      setPops((count) => count + 1)
    }
    window.addEventListener('popstate', popped)
    return () => {
      window.removeEventListener('popstate', popped)
    }
  }, [])

  // Puts the view where the address says when the licences are first drawn,
  // and on every later move of the history (`POP`): Back, Forward, and a
  // followed contents link, which the browser has already landed. On a load
  // the fragment's licence is not drawn yet when the browser looks for it. On
  // Back and Forward the browser would put back only the document's scroll,
  // which at a desktop width leaves `<main>`, the part that scrolls there,
  // where it was, and at a phone's width puts back the view the entry was
  // left at, not the licence the entry names.
  //
  // A fragment that names a licence lands on its heading and focuses it, as
  // following its link does. Any other address, on a change, puts the
  // page's top in view and leaves focus where it is. Keyed on the location
  // object and on the count of the history's moves: the router makes a new
  // location only when one of its fields or the navigation's type changes,
  // and every entry the browser makes for a fragment has the `key` "default"
  // and a null state, so a move between two entries of one fragment changes
  // the count alone. A move that changes the location as well can run the
  // effect once for each, and the second lands where the first did. A layout
  // effect, so the view is not painted in its old place first. Scrolled first
  // and then focused without a scroll of its own, so the heading lands where
  // its `scroll-margin-top` puts it. `scrollIntoView` is optional-chained
  // because jsdom has none.
  useLayoutEffect(() => {
    if (texts === undefined) return
    const last = placed.current
    if (last?.location === location && last.pops === pops) return
    const first = last === undefined
    placed.current = { location, pops }
    if (!first && navigation !== 'POP') return
    const work = WORKS.find(({ id }) => `#${id}` === location.hash)
    if (work !== undefined) {
      const heading = page.current?.querySelector<HTMLElement>(`#${work.id}`)
      heading?.scrollIntoView?.({ block: 'start' })
      heading?.focus({ preventScroll: true })
    } else if (!first) {
      page.current?.scrollIntoView?.({ block: 'start' })
    }
  }, [texts, location, navigation, pops])

  // Back to top's own landing, made before the router goes to the address
  // with no fragment. The router pushes it, or replaces it where the address
  // has no fragment already, and neither is a move of the history, so the
  // effect above leaves it alone. A click with a modifier key is left to the
  // browser, as the router leaves it, so that a browser which opens such a
  // click elsewhere does so; nothing here runs for it. The page is scrolled
  // to as Back to its own address scrolls it, and the title focused without
  // a scroll of its own.
  const toTop = (event: MouseEvent<HTMLAnchorElement>) => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
      return
    }
    page.current?.scrollIntoView?.({ block: 'start' })
    title.current?.focus({ preventScroll: true })
  }
  const top: To = { pathname: location.pathname, search: location.search }

  return (
    <section className="about licence" aria-label="Licence" ref={page}>
      <PageHeader
        level={1}
        title="Licence"
        back={{ to: '/about', label: 'About' }}
        titleRef={title}
      />
      {failure !== undefined && <p role="alert">{failure}</p>}
      {texts === undefined && failure === undefined && (
        <PageLoading drawn={loadingDrawn} />
      )}
      {texts !== undefined && (
        <>
          <nav className="licence-contents" aria-label="Contents">
            <ul>
              {WORKS.map((work) => (
                <li key={work.id}>
                  <a href={`#${work.id}`}>{`${work.name} (${work.licence})`}</a>
                </li>
              ))}
            </ul>
          </nav>
          {WORKS.map((work) => (
            <Licensed
              key={work.id}
              id={work.id}
              name={work.name}
              terms={work.terms}
              text={texts[work.text]}
              top={top}
              onTop={toTop}
            />
          ))}
        </>
      )}
    </section>
  )
}
