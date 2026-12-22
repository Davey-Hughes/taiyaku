/**
 * The library's chrome: the sidebar, and the `<main>` a screen draws into.
 *
 * **The status is read here and handed down**, because the sidebar and the
 * library page draw the same libraries list. It comes from the read store
 * (`pageReads.ts`'s `LIBRARY_STATUS`), so a write that invalidates it moves
 * the sidebar too. `Library` reads it for its library's name, §8's empty
 * states and whether there is anything to search, through `shell.ts`'s
 * context rather than through a prop, so a screen that does not care about
 * it says nothing about it.
 *
 * The theme's tokens throughout — see `styles/tokens.css`.
 */
import {
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from 'react'
import { Link, useLocation, useNavigationType } from 'react-router'
import { AccountMenu } from './AccountMenu'
import {
  BrowseControlsContext,
  BrowsePrefsContext,
  browseModule,
  browseRegistry,
  coverSizeOf,
  loadBrowsePrefs,
} from './browseModule'
import { type Inbox, inboxTotal } from './curation'
import {
  DocumentPreferences,
  libraryPresentation,
  syncDocumentPreferences,
} from './documentPreferences'
import { useGate } from './gate'
import { useDrawnWait, usePrefsMap } from './hooks'
import { useOnReveal } from './pageSlot'
import { type LibraryStatus, narrowedTo } from './library'
import { useLibraryLinks } from './libraryLinks'
import { fieldChanged, sliceFor, sliceReset } from './module'
import { LIBRARY_STATUS, OPEN_PROPOSALS } from './pageReads'
import { barLine, usePhoneBar } from './phoneBar'
import { SIDEBAR_LAYOUT } from './phoneLayout'
import { resetPrefs, savePrefs } from './prefs'
import { landFocus } from './landFocus'
import { ProposalStatus } from './ProposalStatus'
import { useScanFeed } from './scanFeed'
import {
  FloatingSearchContext,
  PreparedLibraryReads,
  ProposalProcessingContext,
  STATUS_FAILED,
  StatusContext,
  useDocumentPaint,
} from './shell'
import { TO_TOP } from './scrollKeeper'
import { useScrollerSwap } from './scrollerSwap'
import { SEARCH_BOX_ID } from './searchHits'
import {
  floatingSearchTop,
  hasBlockingModal,
  isEscapeBlur,
  isHeadAtDock,
  isHeadPinnedAtTop,
  isSearchBoxVisible,
  isSearchHotkey,
  searchScopeOf,
} from './searchHotkey'
import { FloatingSearchBar } from './FloatingSearchBar'
import { PageLoading } from './settingsLayout'
import { Sidebar } from './Sidebar'
import { ThemeControl } from './ThemeControl'
import { usePage } from './usePage'
import { VersionLabel } from './VersionLabel'
import { Wordmark } from './Wordmark'
import { messageOf } from './message'

/**
 * `browseRegistry.all()`, hoisted once. `usePrefsMap`'s persistence effect
 * depends on `modules` by identity (`[modules, map, save]`, `hooks.ts`).
 */
const BROWSE_MODULES = browseRegistry.all()

function saveBrowsePrefs(id: string, prefs: object): void {
  savePrefs(id, prefs)
  syncDocumentPreferences()
}

/**
 * What makes the sidebar column a modal dialog, while — and only while — the
 * drawer is open. Spread rather than written as three conditional props:
 * biome's `useAriaPropsSupportedByRole` refuses `aria-modal` beside a `role`
 * it cannot read statically.
 */
const AS_DIALOG = {
  role: 'dialog',
  'aria-modal': true,
  'aria-label': 'Menu',
} as const

/** Keeps the tab's shared feed polling for the admin badge on any screen. */
function AdminScanFeed() {
  useScanFeed()
  return null
}

function isDesktopLayout(): boolean {
  return (
    barLine() === null &&
    (typeof window.matchMedia !== 'function' ||
      window.matchMedia(SIDEBAR_LAYOUT).matches)
  )
}

function mainPaddingTop(main: HTMLElement): number {
  const value = Number.parseFloat(getComputedStyle(main).paddingTop)
  return Number.isFinite(value) && value > 0 ? value : 16
}

/**
 * Horizontal coordinates of `#library-search`'s inline slot in `.page-head`.
 * While already fixed (`data-pinned` or `data-floating`), reads the live
 * `.select-tools` grid track so desktop resizes stay aligned without unpinning.
 */
function measureInlineSlot(
  box: HTMLInputElement,
): { left: number; width: number } | undefined {
  const label = box.closest<HTMLElement>('.search-box')
  const fixed =
    label !== null &&
    (label.hasAttribute('data-floating') || label.hasAttribute('data-pinned'))
  if (fixed) {
    const tools = box.closest<HTMLElement>('.select-tools')
    const entry = tools?.querySelector<HTMLElement>('.select-entry')
    if (tools && entry) {
      const toolsRect = tools.getBoundingClientRect()
      const entryRect = entry.getBoundingClientRect()
      const marginLeft =
        Number.parseFloat(getComputedStyle(entry).marginLeft) || 0
      const rootRem =
        Number.parseFloat(
          getComputedStyle(document.documentElement).fontSize,
        ) || 16
      const width = Math.min(
        entryRect.left - marginLeft - toolsRect.left,
        32 * rootRem,
      )
      if (width > 0) return { left: toolsRect.left, width }
    }
  }
  const rect = box.getBoundingClientRect()
  return rect.width > 0 ? { left: rect.left, width: rect.width } : undefined
}

function measurePinnedTop(box: HTMLInputElement, head: HTMLElement): number {
  const label = box.closest<HTMLElement>('.search-box')
  if (
    label !== null &&
    (label.hasAttribute('data-floating') || label.hasAttribute('data-pinned'))
  ) {
    const headRect = head.getBoundingClientRect()
    const boxHeight = box.getBoundingClientRect().height
    return headRect.top + Math.max(0, (headRect.height - boxHeight) / 2)
  }
  return box.getBoundingClientRect().top
}

export function Shell({ children }: { children: React.ReactNode }) {
  // **`admin` gates More's proposals and settings entries, and only the
  // gate knows who is asking.** `undefined` — no gate above, which means a test
  // mounting one screen — reads as "no account known" and so as not an admin:
  // what an account may *see* is the server's to enforce, and this chooses
  // only what to draw.
  const admin = useGate()?.who.admin ?? false
  const processing = useContext(ProposalProcessingContext)
  // **Not a page**, so nothing waits on it: the sidebar draws the status
  // once it is known, and a failed read is said above the screen while the
  // libraries already drawn stay. Read when the shell mounts, and again
  // whenever Libraries reads it or a write invalidates it. A failed read with
  // no status kept is handed down as `STATUS_FAILED`, so a screen waiting on
  // the status stops waiting.
  const {
    answers: [status],
    failures: [statusFailure],
  } = usePage<[LibraryStatus]>([LIBRARY_STATUS])
  const failure =
    statusFailure === undefined ? undefined : messageOf(statusFailure)

  // **The reader's own preference machinery, via the reader's own hook.**
  // `hooks.ts`'s `usePrefsMap` is what `App.tsx` uses to load every reader
  // module's slice once and persist it from an effect after every commit; this
  // is that same hook, over `browseRegistry`'s one module instead of the
  // reader's several. `fieldChanged` and `sliceReset` (`module.ts`) are
  // generic over whatever registry they are handed — which is what §4 means by
  // "a second registry, not a second implementation" — but the state and its
  // persistence are the hook's. An updater must stay pure (React may invoke it
  // more than once), so nothing persists from inside `setMap`'s own updater.
  const documentPaint = useDocumentPaint()
  const presentation = useContext(DocumentPreferences)
  const [map, setMap] = usePrefsMap(
    BROWSE_MODULES,
    typeof window === 'undefined'
      ? (_id, defaults) => defaults
      : loadBrowsePrefs,
    saveBrowsePrefs,
  )
  const live = sliceFor(map, browseModule)
  const prefs = useMemo(
    () =>
      documentPaint
        ? { ...browseModule.defaults, ...presentation }
        : { ...live, ...libraryPresentation(live) },
    [documentPaint, live, presentation],
  )

  const change = useCallback(
    (key: string, raw: unknown) => {
      setMap((prev) =>
        fieldChanged(prev, browseRegistry, browseModule.id, key, raw),
      )
    },
    [setMap],
  )

  // **Both halves of the reset are needed and neither is enough** —
  // `module.ts`'s `sliceReset` says so: `resetPrefs` alone satisfies "reload,
  // confirm it persisted" and silently fails "change a setting, confirm it
  // takes effect".
  const reset = useCallback(() => {
    resetPrefs(browseModule.id)
    syncDocumentPreferences()
    setMap((prev) => sliceReset(prev, browseRegistry, browseModule.id))
  }, [setMap])
  const controls = useMemo(() => ({ change, reset }), [change, reset])

  // **The open count on More and its Proposals entry — C3 §6, and the build
  // design's file-structure table.** This component mounts around every
  // screen, so a count is a request on every page load. That request is the
  // cheap one: `GET /api/library/proposals` reads `proposal` — joined to
  // `series` twice for the two titles a row draws, and grouped for the counts
  // — and it neither compiles the rule set nor walks `scan_entry`, which is
  // what the detail and dry-run routes both do. It is admin-only on top of
  // that, so a reader pays nothing.
  //
  // **It uses `counts` and throws the rows away**: there is no counts-only
  // route, and adding one for a badge would be a route to keep in step with
  // the list's own filters for a request that is already cheap.
  //
  // **A failure is swallowed on purpose, unlike the status read above.** A
  // count is an ornament on a link that works without it; the link is drawn
  // either way, and putting a second `role="alert"` over every screen in the
  // library because a badge could not be fetched would be the failure
  // reporting more than the failure costs. Keep the last count until a newer
  // read succeeds.
  const {
    answers: [openInbox],
  } = usePage<[Inbox]>(admin ? [OPEN_PROPOSALS] : [])
  const openProposals =
    openInbox === undefined ? undefined : inboxTotal(openInbox.counts)

  // **The drawer — spec 2026-09-17 §7.1.** In the phone layout the sidebar
  // column is off-canvas and ☰ slides it in; elsewhere ☰ is not drawn, so this
  // never becomes true there. While it is open the bar, `<main>` and status are `inert`,
  // which is what keeps focus and taps inside the column: a browser skips an
  // inert subtree for both. A native `<dialog>` would have done the same, but
  // this column is also the permanent sidebar outside the phone layout, so its
  // content would have had to move between the two. The column carries its own
  // Close button because the scrim sits outside the dialog and ☰ is inert while
  // it is open, so for a screen reader inside the `aria-modal` region neither is
  // a way out of it — a pointer can still tap the scrim.
  const [menuOpen, setMenuOpen] = useState(false)
  const [floatingMode, setFloatingMode] = useState<
    'none' | 'pinned' | 'inline' | 'detached'
  >('none')
  const [searchFocused, setSearchFocused] = useState(false)
  const [floatingTop, setFloatingTop] = useState<number | undefined>(undefined)
  const [floatingLeft, setFloatingLeft] = useState<number | undefined>(
    undefined,
  )
  const [floatingWidth, setFloatingWidth] = useState<number | undefined>(
    undefined,
  )
  // Set when Escape dismisses the scrolled-while-searching bar so further
  // scrolling down does not pop it back up until `.page-head` returns to view,
  // `/` is pressed, or the query changes.
  const dismissedQueryScroll = useRef(false)
  // Distinguishes `/` (which focuses `#library-search`) from scrolling down
  // while searching (which floats the bar without stealing focus).
  const focusFloatingInline = useRef(false)
  const menuButton = useRef<HTMLButtonElement>(null)
  const column = useRef<HTMLDivElement>(null)
  /** Where the skip link sends focus (O174). */
  const mainRef = useRef<HTMLElement>(null)
  const barRef = useRef<HTMLElement>(null)
  const trackRef = useRef<HTMLDivElement>(null)
  // One owner for every page drawn here: the scroller swaps at the phone
  // layout's edge whichever page is drawn, and `main` outlives them all.
  useScrollerSwap(mainRef)
  const location = useLocation()
  const arrival = useNavigationType()
  const searchScope = searchScopeOf(location.search, status)
  /** The scope as a string: `searchScope` is a new object at every render. */
  const searchPage = narrowedTo('/', searchScope.narrow)
  const onLibraryRoute = location.pathname === '/' && searchScope.offered
  const activeLibraryQuery = onLibraryRoute
    ? (new URLSearchParams(location.search).get('q') ?? '')
    : ''
  const searchingLibrary = activeLibraryQuery !== ''
  const inlinePinned = floatingMode === 'pinned' && searchScope.offered
  const inlineFloating = floatingMode === 'inline' && searchScope.offered
  const detachedOpen =
    floatingMode === 'detached' && searchScope.offered && !menuOpen
  const applyInlineSlot = useCallback((box: HTMLInputElement | null) => {
    const slot = box ? measureInlineSlot(box) : undefined
    setFloatingLeft(slot?.left)
    setFloatingWidth(slot?.width)
  }, [])
  const pinAtDock = useCallback(
    (box: HTMLInputElement, head: HTMLElement): boolean => {
      const slot = measureInlineSlot(box)
      if (slot === undefined) return false
      setFloatingTop(measurePinnedTop(box, head))
      setFloatingLeft(slot.left)
      setFloatingWidth(slot.width)
      setFloatingMode('pinned')
      return true
    },
    [],
  )
  const startFloating = useCallback(() => {
    dismissedQueryScroll.current = false
    focusFloatingInline.current = true
    const paddingTop = mainRef.current ? mainPaddingTop(mainRef.current) : 16
    setFloatingTop(floatingSearchTop(barLine(), paddingTop))
    const box = document.getElementById(SEARCH_BOX_ID)
    applyInlineSlot(box instanceof HTMLInputElement ? box : null)
    setFloatingMode('inline')
  }, [applyInlineSlot])
  const stopFloating = useCallback(() => {
    focusFloatingInline.current = false
    setFloatingMode('none')
  }, [])
  const dismissFloating = useCallback(() => {
    dismissedQueryScroll.current = true
    focusFloatingInline.current = false
    setFloatingMode('none')
  }, [])
  const syncDockRef = useRef<() => void>(() => {})
  const syncPinned = useCallback(() => syncDockRef.current(), [])
  const floatingSearch = useMemo(
    () => ({
      floating: inlineFloating,
      pinned: inlinePinned,
      top: floatingTop,
      left: floatingLeft,
      width: floatingWidth,
      startFloating,
      stopFloating,
      dismissFloating,
      syncPinned,
    }),
    [
      inlineFloating,
      inlinePinned,
      floatingTop,
      floatingLeft,
      floatingWidth,
      startFloating,
      stopFloating,
      dismissFloating,
      syncPinned,
    ],
  )
  const { cancel, follow, prepared, waitingFor } = useLibraryLinks()
  const switchDrawn = useDrawnWait(waitingFor !== undefined)
  const switchLoading = switchDrawn && (
    <div className="library-switch-loading">
      <PageLoading drawn />
    </div>
  )
  const closeMenu = () => {
    cancel()
    setMenuOpen(false)
  }
  usePhoneBar(barRef, trackRef, menuOpen, {
    path: location.pathname,
    search: location.search,
    replace: arrival === 'REPLACE',
  })
  const wasOpen = useRef(false)
  // A page shown again from under a reader arrives with the drawer and
  // floating search bar closed, as any arrival does, in the commit that shows
  // it, and nothing takes focus.
  useOnReveal(() => {
    setMenuOpen(false)
    wasOpen.current = false
    dismissedQueryScroll.current = false
    focusFloatingInline.current = false
    setSearchFocused(false)
    setFloatingMode('none')
  })

  // Route, library or group changes close any floating search bar without
  // interfering with `?q=` updates typed into the floating `#library-search`
  // on `/`.
  // Runs in `useLayoutEffect` ahead of the pin sync so navigating straight to
  // `/?q=…` pins before paint.
  // biome-ignore lint/correctness/useExhaustiveDependencies: route and scope are triggers that end floating search.
  useLayoutEffect(() => {
    dismissedQueryScroll.current = false
    focusFloatingInline.current = false
    setFloatingMode('none')
  }, [location.pathname, searchPage])

  const prevLibraryQuery = useRef(activeLibraryQuery)
  useLayoutEffect(() => {
    if (prevLibraryQuery.current !== activeLibraryQuery) {
      prevLibraryQuery.current = activeLibraryQuery
      dismissedQueryScroll.current = false
    }
  }, [activeLibraryQuery])

  // Track focus on `#library-search` so desktop `/` can pin the box at the dock
  // before the user starts scrolling down.
  useEffect(() => {
    if (!onLibraryRoute) {
      setSearchFocused(false)
      return
    }
    const main = mainRef.current
    if (!main) return
    setSearchFocused(document.activeElement?.id === SEARCH_BOX_ID)
    const onFocusIn = (event: FocusEvent) => {
      if ((event.target as Element | null)?.id === SEARCH_BOX_ID) {
        setSearchFocused(true)
      }
    }
    const onFocusOut = (event: FocusEvent) => {
      if ((event.target as Element | null)?.id === SEARCH_BOX_ID) {
        setSearchFocused(false)
      }
    }
    main.addEventListener('focusin', onFocusIn)
    main.addEventListener('focusout', onFocusOut)
    return () => {
      main.removeEventListener('focusin', onFocusIn)
      main.removeEventListener('focusout', onFocusOut)
    }
  }, [onLibraryRoute])

  const syncDockPin = useCallback(() => {
    if (floatingMode === 'inline' || floatingMode === 'detached') return
    const main = mainRef.current
    const head = main?.querySelector<HTMLElement>('.page-head')
    const box = document.getElementById(SEARCH_BOX_ID)
    const willFollow =
      searchFocused || (searchingLibrary && !dismissedQueryScroll.current)
    const canPin =
      onLibraryRoute &&
      failure === undefined &&
      willFollow &&
      isDesktopLayout() &&
      main !== null &&
      head !== null &&
      head !== undefined &&
      box instanceof HTMLInputElement &&
      isHeadPinnedAtTop(head, main, barLine(), mainPaddingTop(main))
    if (canPin && floatingMode === 'none') {
      pinAtDock(box, head)
    } else if (!canPin && floatingMode === 'pinned') {
      // Releases only a box still pinned: `Library`'s layout effect runs first
      // in the same commit, and a grid scroll it restores floats the box. Set
      // to 'none' over that, the box is out of view until the scroll is heard.
      setFloatingMode((mode) => (mode === 'pinned' ? 'none' : mode))
    }
  }, [
    onLibraryRoute,
    searchingLibrary,
    searchFocused,
    floatingMode,
    failure,
    pinAtDock,
  ])
  useLayoutEffect(() => {
    syncDockRef.current = syncDockPin
    syncDockPin()
  }, [syncDockPin])

  // Keep pinned or floating inline coordinates aligned across desktop resizes,
  // update phone/desktop vertical offset across layout changes, and release
  // `pinned` immediately if the viewport enters phone layout.
  useEffect(() => {
    if (!inlinePinned && !inlineFloating) return
    if (typeof ResizeObserver === 'undefined') return
    const main = mainRef.current
    if (!main) return
    const head = main.querySelector<HTMLElement>('.page-head')
    const syncGeometry = () => {
      const topLine = barLine()
      const paddingTop = mainPaddingTop(main)
      if (inlineFloating) {
        setFloatingTop(floatingSearchTop(topLine, paddingTop))
      }
      const box = document.getElementById(SEARCH_BOX_ID)
      const unpin = () => setFloatingMode((m) => (m === 'pinned' ? 'none' : m))
      if (!(box instanceof HTMLInputElement) || !isDesktopLayout()) {
        if (inlinePinned) unpin()
        return
      }
      if (inlinePinned) {
        if (main.scrollTop > 0) return
        if (!head || !isHeadPinnedAtTop(head, main, topLine, paddingTop)) {
          unpin()
          return
        }
        setFloatingTop(measurePinnedTop(box, head))
      }
      applyInlineSlot(box)
    }
    const observer = new ResizeObserver(syncGeometry)
    observer.observe(main)
    if (head) observer.observe(head)
    return () => observer.disconnect()
  }, [inlinePinned, inlineFloating, applyInlineSlot])

  // Focus `#library-search` after `data-floating` puts it in the viewport,
  // only when invoked by `/` (or kept focused after restoring scroll), never
  // when scrolling down during an active search.
  useLayoutEffect(() => {
    if (!inlineFloating || !focusFloatingInline.current) return
    focusFloatingInline.current = false
    document.getElementById(SEARCH_BOX_ID)?.focus({ preventScroll: true })
  }, [inlineFloating])

  // Track scroll on `/` to: (1) unfloat and clear dismissal when `.page-head`
  // returns to view (staying pinned at the dock when still scroll-following),
  // (2) auto-float when `#library-search` is focused or while actively
  // searching (unless dismissed with Escape), and (3) keep
  // `--floating-search-top` clear of the sticky phone bar (including detached).
  useEffect(() => {
    if (!inlineFloating && !inlinePinned && !detachedOpen && !onLibraryRoute) {
      return
    }
    const sync = () => {
      const topLine = barLine()
      const main = mainRef.current
      if (!main) return
      const paddingTop = mainPaddingTop(main)
      if (detachedOpen) {
        setFloatingTop(floatingSearchTop(topLine, paddingTop))
        return
      }
      const head = main.querySelector<HTMLElement>('.page-head')
      if (!head) return
      const headVisible = isHeadAtDock(
        head,
        main,
        topLine,
        window.innerHeight,
        paddingTop,
      )
      if (headVisible) {
        dismissedQueryScroll.current = false
        const box = document.getElementById(SEARCH_BOX_ID)
        const willFollow =
          (box instanceof HTMLInputElement && document.activeElement === box) ||
          searchingLibrary
        if (
          willFollow &&
          isDesktopLayout() &&
          box instanceof HTMLInputElement &&
          isHeadPinnedAtTop(head, main, topLine, paddingTop)
        ) {
          if (!inlinePinned) {
            focusFloatingInline.current = false
            if (!pinAtDock(box, head) && inlineFloating) {
              setFloatingMode('none')
            }
          }
          return
        }
        if (inlineFloating || inlinePinned) {
          focusFloatingInline.current = false
          setFloatingMode('none')
        }
        return
      }
      if (inlineFloating) {
        setFloatingTop(floatingSearchTop(topLine, paddingTop))
        return
      }
      const box = document.getElementById(SEARCH_BOX_ID)
      const willFollow =
        box instanceof HTMLInputElement &&
        (document.activeElement === box ||
          (searchingLibrary && !dismissedQueryScroll.current))
      if (willFollow) {
        focusFloatingInline.current = false
        if (!inlinePinned || topLine !== null) {
          setFloatingTop(floatingSearchTop(topLine, paddingTop))
          applyInlineSlot(box)
        }
        setFloatingMode('inline')
      } else if (inlinePinned) {
        setFloatingMode('none')
      }
    }
    const main = mainRef.current
    main?.addEventListener('scroll', sync, { passive: true })
    window.addEventListener('scroll', sync, { passive: true })
    return () => {
      main?.removeEventListener('scroll', sync)
      window.removeEventListener('scroll', sync)
    }
  }, [
    inlineFloating,
    inlinePinned,
    detachedOpen,
    onLibraryRoute,
    searchingLibrary,
    applyInlineSlot,
    pinAtDock,
  ])

  // Pressing Escape while the floating bar is visible (even unfocused, after
  // scrolling down during an active search) hides the floating bar.
  useEffect(() => {
    if (!inlineFloating) return
    const onEscape = (event: KeyboardEvent) => {
      if (
        event.defaultPrevented ||
        menuOpen ||
        hasBlockingModal(document) ||
        !isEscapeBlur({
          key: event.key,
          isComposing: event.isComposing,
          keyCode: event.keyCode,
        })
      ) {
        return
      }
      event.preventDefault()
      dismissFloating()
    }
    document.addEventListener('keydown', onEscape)
    return () => document.removeEventListener('keydown', onEscape)
  }, [inlineFloating, menuOpen, dismissFloating])

  // Close any floating search bar if a status update removes the active
  // library or group, or leaves no libraries.
  useEffect(() => {
    if (floatingMode !== 'none' && !searchScope.offered) {
      dismissedQueryScroll.current = false
      focusFloatingInline.current = false
      setFloatingMode('none')
    }
  }, [floatingMode, searchScope.offered])

  // Listener lives inside Shell so Activity tears it down when hiding the page
  // beneath a reader.
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (
        !isSearchHotkey(event, menuOpen || hasBlockingModal(document)) ||
        !searchScope.offered
      ) {
        return
      }
      event.preventDefault()
      const box = document.getElementById(SEARCH_BOX_ID)
      if (box instanceof HTMLInputElement) {
        if (
          !inlineFloating &&
          isSearchBoxVisible(
            box,
            mainRef.current,
            barLine(),
            window.innerHeight,
          )
        ) {
          box.focus({ preventScroll: true })
          return
        }
        dismissedQueryScroll.current = false
        focusFloatingInline.current = true
        const paddingTop = mainRef.current
          ? mainPaddingTop(mainRef.current)
          : 16
        setFloatingTop(floatingSearchTop(barLine(), paddingTop))
        if (inlineFloating) {
          // Already floating unfocused (scrolled while searching): focus now.
          focusFloatingInline.current = false
          box.focus({ preventScroll: true })
        } else {
          applyInlineSlot(box)
          setFloatingMode('inline')
        }
        return
      }
      const paddingTop = mainRef.current ? mainPaddingTop(mainRef.current) : 16
      setFloatingTop(floatingSearchTop(barLine(), paddingTop))
      setFloatingLeft(undefined)
      setFloatingWidth(undefined)
      setFloatingMode('detached')
    }
    document.addEventListener('keydown', onKeyDown)
    return () => document.removeEventListener('keydown', onKeyDown)
  }, [menuOpen, inlineFloating, searchScope.offered, applyInlineSlot])

  // Focus follows the drawer: to the navigation's first link on opening,
  // the Libraries heading's, with Close one Shift+Tab back and the wordmark,
  // which leads to the same place, one more; back to ☰ on closing, and only
  // on a close, so the first render moves nothing.
  useEffect(() => {
    if (menuOpen) {
      column.current?.querySelector<HTMLElement>('nav a[href]')?.focus()
    } else if (wasOpen.current) {
      menuButton.current?.focus()
    }
    wasOpen.current = menuOpen
  }, [menuOpen])

  // Escape closes it, and so does the window leaving the phone layout, where
  // the column is the sidebar again and nothing would be left to close it
  // with. `matchMedia` is checked for because jsdom has none.
  useEffect(() => {
    if (!menuOpen) return
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== 'Escape' || event.defaultPrevented) return
      event.preventDefault()
      setMenuOpen(false)
    }
    const sidebar =
      typeof window.matchMedia === 'function'
        ? window.matchMedia(SIDEBAR_LAYOUT)
        : undefined
    const onSidebar = () => {
      if (sidebar?.matches) setMenuOpen(false)
    }
    document.addEventListener('keydown', onKey)
    sidebar?.addEventListener('change', onSidebar)
    return () => {
      document.removeEventListener('keydown', onKey)
      sidebar?.removeEventListener('change', onSidebar)
    }
  }, [menuOpen])

  // Any navigation closes the drawer: a link inside it, and the browser's own
  // back button alike.
  // biome-ignore lint/correctness/useExhaustiveDependencies: `location` is a trigger, not a closure read — the body reads nothing from it.
  useEffect(() => {
    setMenuOpen(false)
  }, [location])

  // Clearing an active query while unfocused drops any scrolled-while-searching
  // floating bar immediately so an empty bar does not stay floating on scroll.
  useEffect(() => {
    if (
      !searchingLibrary &&
      inlineFloating &&
      document.activeElement?.id !== SEARCH_BOX_ID
    ) {
      focusFloatingInline.current = false
      setFloatingMode('none')
    }
  }, [searchingLibrary, inlineFloating])

  const classes = ['library', menuOpen ? 'menu-open' : '']
    .filter(Boolean)
    .join(' ')
  return (
    <BrowsePrefsContext.Provider value={prefs}>
      <BrowseControlsContext.Provider value={controls}>
        <StatusContext.Provider
          value={
            status ?? (statusFailure === undefined ? undefined : STATUS_FAILED)
          }
        >
          {admin && processing === undefined && <AdminScanFeed />}
          <div className={classes} data-cover-size={coverSizeOf(prefs)}>
            {/* O174: a sighted keyboard user's way past the sidebar. Focus
                  moves by hand rather than by following `#content`, which
                  would put a fragment in the URL and a history entry for Back
                  to walk through. `preventScroll`, because at phone width the
                  bar is sticky and would cover `main`'s top edge. `inert` with
                  the bar and `main`, so the drawer's trap stays sealed.

                  **`main` is focusable only while it holds this focus.** A
                  standing `tabIndex` would make it take focus on every click
                  on plain text inside it, and the next `Tab` would start from
                  its top rather than from the click. So the attribute goes on
                  here and comes off when focus leaves. While `main` holds that
                  focus a click on plain text inside it still lands on `main`,
                  until focus next moves. */}
            {/* biome-ignore lint/a11y/useValidAnchor: a link and not a button — it has a destination, `#content`, and the handler goes there without leaving the fragment in the URL. */}
            <a
              className="skip-link"
              href="#content"
              inert={menuOpen}
              onClick={(event) => {
                event.preventDefault()
                const main = mainRef.current
                if (!main) return
                landFocus(main)
              }}
            >
              Skip to content
            </a>
            {/* The bar is sticky inside its track, whose height
                  `phoneBar.ts` sets, so it goes up with the page; the clip
                  around the track keeps it from making the page taller. */}
            <div className="phone-bar-clip">
              <div ref={trackRef} className="phone-bar-track">
                <header ref={barRef} className="phone-bar" inert={menuOpen}>
                  <button
                    ref={menuButton}
                    type="button"
                    className="menu-button"
                    aria-label="Menu"
                    aria-expanded={menuOpen}
                    aria-controls="library-menu"
                    onClick={() => {
                      setFloatingMode((m) => (m === 'detached' ? 'none' : m))
                      setMenuOpen(true)
                    }}
                  >
                    <svg viewBox="0 0 24 24" aria-hidden="true">
                      <path d="M4 7h16M4 12h16M4 17h16" />
                    </svg>
                  </button>
                  {/* Named for where it goes, and landing at its top, as the
                      column's wordmark is. */}
                  <Link
                    to="/"
                    state={TO_TOP}
                    className="home"
                    aria-label="taiyaku, Libraries"
                    aria-busy={waitingFor === '/' || undefined}
                    onClick={(event) => follow(event, '/')}
                  >
                    <Wordmark />
                  </Link>
                  {/* Search is the Library view's bar: this goes there, keeping
                      the library or group and the query when it is already on
                      that view, and the view focuses the box. Already there, the
                      box is focused here, inside the tap, so iOS raises its
                      keyboard. */}
                  <Link
                    to={{
                      pathname: '/',
                      search: location.pathname === '/' ? location.search : '',
                    }}
                    state={{ focusSearch: true }}
                    className="search"
                    aria-label="Search"
                    onClick={() => {
                      document.getElementById(SEARCH_BOX_ID)?.focus()
                    }}
                  >
                    <svg viewBox="0 0 24 24" aria-hidden="true">
                      <circle cx="11" cy="11" r="6" />
                      <path d="M16 16l4 4" />
                    </svg>
                  </Link>
                </header>
              </div>
            </div>
            <div
              id="library-menu"
              ref={column}
              className="sidebar-column"
              {...(menuOpen ? AS_DIALOG : {})}
            >
              {/* The way to `/`, as the Libraries heading is (the
                      user's ruling of 2026-10-26), named for both. It lands
                      at the top as the heading does, `/` already drawn
                      included, so it carries the heading's `TO_TOP`. */}
              <Link
                to="/"
                state={TO_TOP}
                className="wordmark-home"
                aria-label="taiyaku, Libraries"
                aria-busy={waitingFor === '/' || undefined}
                onClick={(event) => follow(event, '/')}
              >
                <Wordmark />
              </Link>
              <button
                type="button"
                className="menu-close"
                aria-label="Close menu"
                onClick={closeMenu}
              >
                <svg viewBox="0 0 24 24" aria-hidden="true">
                  <path d="M6 6l12 12M18 6L6 18" />
                </svg>
              </button>
              <Sidebar
                libraries={status?.libraries ?? []}
                arrangement={status?.arrangement}
                onLibraryClick={follow}
                waitingFor={waitingFor}
              />
              {menuOpen && switchLoading}
              {/* Theme last (the user's ruling of 2026-10-27): a
                      browser draws a hovered link's address over the
                      window's bottom-left corner, so Theme, which holds no
                      link, takes that corner, and the label and More stand
                      above it. */}
              <div className="sidebar-foot">
                <VersionLabel />
                <AccountMenu admin={admin} openProposals={openProposals} />
                <ThemeControl />
              </div>
            </div>
            {menuOpen && (
              <button
                type="button"
                className="scrim"
                aria-label="Close menu"
                tabIndex={-1}
                onClick={closeMenu}
              />
            )}
            <main id="content" ref={mainRef} inert={menuOpen}>
              {failure !== undefined && <p role="alert">{failure}</p>}
              <FloatingSearchContext.Provider value={floatingSearch}>
                <PreparedLibraryReads value={prepared}>
                  {children}
                </PreparedLibraryReads>
              </FloatingSearchContext.Provider>
            </main>
            {detachedOpen && (
              <FloatingSearchBar
                narrow={searchScope.narrow}
                placeholder={searchScope.placeholder}
                top={floatingTop}
                onClose={stopFloating}
              />
            )}
            {admin && <ProposalStatus inert={menuOpen} />}
            {!menuOpen && switchLoading}
          </div>
        </StatusContext.Provider>
      </BrowseControlsContext.Provider>
    </BrowsePrefsContext.Provider>
  )
}
