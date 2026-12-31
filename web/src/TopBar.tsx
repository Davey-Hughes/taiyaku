import {
  type CSSProperties,
  type KeyboardEvent,
  type MouseEvent,
  type ReactNode,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import { Link } from 'react-router'
import { HeldButton } from './HeldButton'
import { type AnyLayout, PAGED_WORDS } from './layouts'
import { TOGGLE_KEY as FULLSCREEN_KEY } from './modules/fullscreen'
import { READ_KEY } from './modules/readAloud'
import { TOGGLE_KEY as SETTINGS_KEY } from './modules/settings'
import type { Mode } from './pairing'
import { PHONE_LAYOUT } from './phoneLayout'

/**
 * Each layout drawn rather than named (spec 2026-09-17 §8.3): at 390 px the
 * words would leave the title almost no room. Its words stay in the button as
 * visually hidden text, so its accessible name — and the `textContent` the
 * reader's tests find it by — is what the reader calls it (`layouts.ts`),
 * and its `title` shows the same words to a mouse. A touch screen shows no
 * `title`, so it says nothing the name and the pressed state do not.
 */
const ICONS: Record<AnyLayout, ReactNode> = {
  single: <rect x="7" y="4" width="10" height="16" />,
  two: (
    <>
      <rect x="3" y="5" width="8" height="14" />
      <rect x="13" y="5" width="8" height="14" />
    </>
  ),
  scroll: (
    <>
      <rect x="7" y="2" width="10" height="9" />
      <rect x="7" y="13" width="10" height="9" />
    </>
  ),
  compare: (
    <>
      <rect x="2" y="5" width="8" height="14" />
      <rect x="14" y="5" width="8" height="14" />
      <path d="M10 10h4M10 14h4" />
    </>
  ),
  interlinear: <path d="M4 6h16M7 9.5h10M4 14h16M7 17.5h10" />,
}

/**
 * Whether a click on a link follows it in this tab: the main button, with no
 * key held that opens it elsewhere.
 */
const followsInPlace = (event: MouseEvent) =>
  event.button === 0 &&
  !(event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)

/**
 * The two-page switch's name, kept pressed or not as `PAGED_WORDS` is; the
 * hover text adds on or off, why it does nothing where it does nothing, and
 * its key.
 */
const TWO_PAGES_WORDS = 'Two pages'

/** An open book: the two-page switch. */
const TWO_PAGES_ICON = (
  <>
    <path d="M12 6.5C9.8 5.2 6.8 4.8 3.5 5.2v13c3.3-.4 6.3 0 8.5 1.3 2.2-1.3 5.2-1.7 8.5-1.3v-13c-3.3-.4-6.3 0-8.5 1.3z" />
    <path d="M12 6.5v13" />
  </>
)

/** A page and the way it turns: the book reader's paged switch. */
const PAGED_ICON = (
  <>
    <rect x="4" y="4" width="11" height="16" />
    <path d="M18 9l3 3-3 3" />
  </>
)

// Docked to the reader's top edge like the bottom bar to its bottom, and for
// the same reason: absolutely positioned against `App.tsx`'s root, so showing
// it never resizes the page area. The height is the bar's rows plus the top
// safe area, which the padding keeps clear. `zIndex: 3` stands it over the
// page's own layers — `Annotations`' overlay is at 2.
const barStyle: CSSProperties = {
  position: 'absolute',
  top: 0,
  left: 0,
  right: 0,
  zIndex: 3,
  boxSizing: 'border-box',
  height: 'calc(var(--reader-top-bar) + var(--safe-top))',
  display: 'var(--reader-top-display, flex)',
  alignItems: 'center',
  gap: 'var(--reader-bar-gap, var(--space-2))',
  padding:
    'var(--safe-top) calc(var(--space-2) + var(--safe-right)) 0 calc(var(--space-3) + var(--safe-left))',
}

export interface TopBarProps<L extends AnyLayout = Mode> {
  /** The work's title, from the library — absent until it answers, or if it never does. */
  title?: string
  /** `Vol. N · <label>` for the edition on screen, or its key alone — `readerTitle.ts`. */
  editionLine: string
  /**
   * The series the work is filed in, linked ahead of the edition line; absent
   * until the library answers, if it never does, and for a work filed in no
   * series, which has no page to link to (spec C1 §5.4).
   */
  series?: { id: number; title: string }
  /**
   * Whether the way out goes to that series' page: a plain click on its name
   * then takes the way out, as the button does, and a modified or middle
   * click opens the link as any link's does.
   */
  seriesLeaves?: boolean
  /**
   * The layouts the reader offers, in the order drawn, the one shown, and its
   * switch; a reader with none draws no layout group.
   */
  layouts?: readonly L[]
  /** What the reader calls each layout: its button's name and hover text. */
  layoutWords: Record<L, string>
  mode?: L
  onMode?: (mode: L) => void
  /**
   * Whether the layouts are one menu button named by the layout on screen
   * rather than a row of icons: the book reader's, whose views need words
   * that no icon says.
   */
  layoutMenu?: boolean
  /**
   * Hide translation, drawn in the layout menu wherever it is given; the
   * reader gives it only where there is a translation to hide.
   */
  hideTranslation?: { on: boolean; onToggle: () => void }
  /** Whether the text is turned page by page, and its switch, drawn in the layout group, or alone in it. */
  paged?: boolean
  onPaged?: () => void
  /**
   * Whether a paged text shows two pages side by side, and its switch, drawn
   * after the paged switch while paged; why it does nothing now, where it
   * does nothing, and its key, where it is given one, both said in its hover
   * text.
   */
  twoPages?: boolean
  onTwoPages?: () => void
  twoPagesIdle?: string
  twoPagesKey?: string
  /**
   * Whether the read aloud panel is open, and its toggle: the book reader's,
   * drawn before ⚙ only where given, so the page reader's bar is as it was.
   */
  readAloud?: { open: boolean; onToggle: () => void }
  /** Whether browser fullscreen is active, and its toggle, drawn before ⚙ where given. */
  fullscreen?: { active: boolean; onToggle: () => void }
  /** Whether the settings panel is open, which ⚙ toggles. */
  settingsOpen: boolean
  onSettings: () => void
  /** The way out (`back.ts`), and the word its button names it by. */
  onLeave: () => void
  leaveWord?: string
  /** `Chrome`'s fade, applied to the bar as one piece. */
  style?: CSSProperties
}

/**
 * The reader's top bar (spec 2026-09-17 §8.3): the way back, named for where
 * it goes, what is being read and the series it is in, the layout, and
 * settings. `Chrome` shows it with the bottom bar and takes both away
 * together, and draws neither while correcting, when `CorrectionBanner` has
 * the top edge.
 *
 * It holds no state: the layout is `App.tsx`'s `layout` preference, the same
 * slice the settings panel's Layout section writes, and ⚙ flips the same flag
 * the `s` key does.
 */
export function TopBar<L extends AnyLayout = Mode>({
  title,
  editionLine,
  series,
  seriesLeaves = false,
  layouts,
  layoutWords,
  mode,
  onMode,
  layoutMenu = false,
  hideTranslation,
  paged,
  onPaged,
  twoPages,
  onTwoPages,
  twoPagesIdle,
  twoPagesKey,
  readAloud,
  fullscreen,
  settingsOpen,
  onSettings,
  onLeave,
  leaveWord = 'Library',
  style,
}: TopBarProps<L>) {
  const switchable = layouts && mode !== undefined && onMode
  const [menuOpen, setMenuOpen] = useState<MenuOpen>(false)
  const fullscreenButton = useRef<HTMLButtonElement>(null)
  const settingsButton = useRef<HTMLButtonElement>(null)
  const fullscreenActive = fullscreen?.active
  useLayoutEffect(() => {
    if (
      fullscreenActive === false &&
      document.activeElement === fullscreenButton.current &&
      window.matchMedia?.(PHONE_LAYOUT).matches
    ) {
      settingsButton.current?.focus()
    }
  }, [fullscreenActive])
  const fullscreenWord = fullscreen?.active
    ? 'Exit fullscreen'
    : 'Enter fullscreen'
  return (
    <div
      className="reader-top-bar"
      data-ring="top"
      // A docked panel stands at the bar's level, and drawn after it, would
      // cover the menu hanging below the bar.
      style={{ ...barStyle, ...(menuOpen && { zIndex: 4 }), ...style }}
    >
      <button type="button" className="reader-back" onClick={onLeave}>
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M15 5l-7 7 7 7" />
        </svg>
        {leaveWord}
      </button>
      <div className="reader-title">
        {title !== undefined && (
          <span className="reader-title-work">{title}</span>
        )}
        <span className="reader-title-line">
          {series !== undefined && (
            <Link
              className="reader-title-series"
              to={`/series/${series.id}`}
              onClick={(event) => {
                if (!seriesLeaves || !followsInPlace(event)) return
                // The link's push would put the page over the reader, for
                // Back to reopen it; the way out goes back to the page under
                // the reader, as it was left, or puts the page in the
                // reader's place where none is under it, and Back from it
                // goes on back.
                event.preventDefault()
                onLeave()
              }}
            >
              <span className="reader-title-series-name">{series.title}</span>
            </Link>
          )}
          <span className="reader-title-edition">
            {series !== undefined && ' · '}
            {editionLine}
          </span>
        </span>
      </div>
      {switchable && layoutMenu && (
        <LayoutMenu
          open={menuOpen}
          setOpen={setMenuOpen}
          layouts={layouts}
          layoutWords={layoutWords}
          mode={mode}
          onMode={onMode}
          hideTranslation={hideTranslation}
        />
      )}
      {((switchable && !layoutMenu) || onPaged) && (
        <div className="reader-layout" role="group" aria-label="Layout">
          {switchable &&
            !layoutMenu &&
            layouts.map((m) => (
              <button
                key={m}
                type="button"
                aria-pressed={m === mode}
                title={layoutWords[m]}
                onClick={() => onMode(m)}
              >
                <svg viewBox="0 0 24 24" aria-hidden="true">
                  {ICONS[m]}
                </svg>
                <span className="visually-hidden">{layoutWords[m]}</span>
              </button>
            ))}
          {onPaged && (
            <button
              type="button"
              aria-pressed={paged}
              title={`${PAGED_WORDS}: ${paged ? 'on' : 'off'}`}
              onClick={onPaged}
            >
              <svg viewBox="0 0 24 24" aria-hidden="true">
                {PAGED_ICON}
              </svg>
              <span className="visually-hidden">{PAGED_WORDS}</span>
            </button>
          )}
          {paged && onTwoPages && (
            <HeldButton
              type="button"
              held={Boolean(twoPagesIdle)}
              aria-pressed={twoPages}
              title={`${TWO_PAGES_WORDS}: ${twoPages ? 'on' : 'off'}${
                twoPagesIdle ? `, ${twoPagesIdle}` : ''
              }${twoPagesKey ? ` (${twoPagesKey})` : ''}`}
              onClick={onTwoPages}
            >
              <svg viewBox="0 0 24 24" aria-hidden="true">
                {TWO_PAGES_ICON}
              </svg>
              <span className="visually-hidden">{TWO_PAGES_WORDS}</span>
            </HeldButton>
          )}
        </div>
      )}
      {readAloud && (
        <button
          type="button"
          className="reader-icon-button"
          aria-expanded={readAloud.open}
          title={`Read aloud (${READ_KEY})`}
          onClick={readAloud.onToggle}
        >
          <svg viewBox="0 0 24 24" aria-hidden="true">
            <path d="M4 9.5h3.5L12 5.5v13l-4.5-4H4z" />
            <path d="M15.5 9a4.5 4.5 0 0 1 0 6M18 6.5a8 8 0 0 1 0 11" />
          </svg>
          <span className="visually-hidden">Read aloud</span>
        </button>
      )}
      {fullscreen && (
        <button
          type="button"
          ref={fullscreenButton}
          className="reader-icon-button reader-fullscreen"
          aria-pressed={fullscreen.active}
          title={`${fullscreenWord} (${FULLSCREEN_KEY})`}
          onClick={fullscreen.onToggle}
        >
          <svg viewBox="0 0 24 24" aria-hidden="true">
            <path
              d={
                fullscreen.active
                  ? 'M9 4v5H4M15 4v5h5M20 15h-5v5M4 15h5v5'
                  : 'M4 9V4h5M15 4h5v5M20 15v5h-5M9 20H4v-5'
              }
            />
          </svg>
          <span className="visually-hidden">{fullscreenWord}</span>
        </button>
      )}
      <button
        type="button"
        ref={settingsButton}
        className="reader-icon-button"
        aria-expanded={settingsOpen}
        title={`Settings (${SETTINGS_KEY})`}
        onClick={onSettings}
      >
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <circle cx="12" cy="12" r="3" />
          <path d="M10.39 5.29L10.76 2.78L13.24 2.78L13.61 5.29L15.61 6.12L17.64 4.61L19.39 6.36L17.88 8.39L18.71 10.39L21.22 10.76L21.22 13.24L18.71 13.61L17.88 15.61L19.39 17.64L17.64 19.39L15.61 17.88L13.61 18.71L13.24 21.22L10.76 21.22L10.39 18.71L8.39 17.88L6.36 19.39L4.61 17.64L6.12 15.61L5.29 13.61L2.78 13.24L2.78 10.76L5.29 10.39L6.12 8.39L4.61 6.36L6.36 4.61L8.39 6.12Z" />
        </svg>
        <span className="visually-hidden">Settings</span>
      </button>
    </div>
  )
}

const HIDE_TRANSLATION_WORDS = 'Hide translation'

/** Closed, or open with focus on the item an opening key asks for. */
type MenuOpen = 'first' | 'last' | false

const itemsOf = (menu: HTMLElement | null) => [
  ...(menu?.querySelectorAll<HTMLElement>('[role^="menuitem"]') ?? []),
]

/**
 * The layouts as a menu button (WAI-ARIA's menu button pattern): opened, focus
 * goes to the layout on screen, the arrows, Home and End move among the
 * items, and Escape closes it, focus back on the button. A press outside or
 * focus leaving closes it too. While it is open it keeps every key from the
 * reader, as a panel does, so a letter typed there turns no page under it.
 */
function LayoutMenu<L extends AnyLayout>({
  open,
  setOpen,
  layouts,
  layoutWords,
  mode,
  onMode,
  hideTranslation,
}: {
  open: MenuOpen
  setOpen: (open: MenuOpen | ((was: MenuOpen) => MenuOpen)) => void
  layouts: readonly L[]
  layoutWords: Record<L, string>
  mode: L
  onMode: (mode: L) => void
  hideTranslation?: { on: boolean; onToggle: () => void }
}) {
  const wrap = useRef<HTMLDivElement>(null)
  const button = useRef<HTMLButtonElement>(null)
  const menu = useRef<HTMLDivElement>(null)
  const menuId = useId()
  useEffect(() => {
    if (!open) return
    const all = itemsOf(menu.current)
    const checked = all.find(
      (i) =>
        i.getAttribute('role') === 'menuitemradio' &&
        i.getAttribute('aria-checked') === 'true',
    )
    ;(open === 'last' ? all.at(-1) : (checked ?? all[0]))?.focus()
    // A press outside, or focus going elsewhere, Tab's included.
    const onAway = (event: Event) => {
      const target = event.target
      if (!(target instanceof Node && wrap.current?.contains(target)))
        setOpen(false)
    }
    document.addEventListener('pointerdown', onAway)
    document.addEventListener('focusin', onAway)
    return () => {
      document.removeEventListener('pointerdown', onAway)
      document.removeEventListener('focusin', onAway)
    }
  }, [open, setOpen])
  const closed = () => {
    setOpen(false)
    button.current?.focus()
  }
  const onMenuKey = (event: KeyboardEvent) => {
    if (event.key === 'Tab') return
    event.stopPropagation()
    const all = itemsOf(menu.current)
    const at = all.indexOf(document.activeElement as HTMLElement)
    const to = {
      ArrowDown: (at + 1) % all.length,
      ArrowUp: (at - 1 + all.length) % all.length,
      Home: 0,
      End: all.length - 1,
    }[event.key]
    if (to !== undefined) {
      event.preventDefault()
      all[to]?.focus()
    } else if (event.key === 'Escape') {
      event.preventDefault()
      closed()
    }
  }
  return (
    <div className="reader-layout-menu" ref={wrap}>
      <button
        type="button"
        ref={button}
        aria-haspopup="menu"
        aria-expanded={open !== false}
        aria-controls={open ? menuId : undefined}
        onClick={() => setOpen((was) => (was ? false : 'first'))}
        onKeyDown={(event) => {
          if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return
          event.preventDefault()
          event.stopPropagation()
          setOpen(event.key === 'ArrowUp' ? 'last' : 'first')
        }}
      >
        <span className="visually-hidden">Editions: </span>
        <span className="reader-layout-menu-words">{layoutWords[mode]}</span>
        <svg viewBox="0 0 12 12" aria-hidden="true">
          <path d="M3 4.5l3 3 3-3" />
        </svg>
      </button>
      {open && (
        <div
          id={menuId}
          ref={menu}
          role="menu"
          aria-label="Editions"
          className="reader-layout-menu-list"
          onKeyDown={onMenuKey}
        >
          {layouts.map((m) => (
            <button
              key={m}
              type="button"
              role="menuitemradio"
              aria-checked={m === mode}
              tabIndex={-1}
              onClick={() => {
                onMode(m)
                closed()
              }}
            >
              {layoutWords[m]}
            </button>
          ))}
          {hideTranslation && (
            <>
              <hr />
              <button
                type="button"
                role="menuitemcheckbox"
                aria-checked={hideTranslation.on}
                tabIndex={-1}
                onClick={() => {
                  hideTranslation.onToggle()
                  closed()
                }}
              >
                {HIDE_TRANSLATION_WORDS}
              </button>
            </>
          )}
        </div>
      )}
    </div>
  )
}
