/**
 * Pure hotkey, scroll-viewport visibility, and scoping helpers for the library
 * search shortcut (`/`). Kept free of DOM globals and React so every rule is
 * tested in the `node` project.
 */
import { controlKind } from './keys'
import { type LibraryStatus, libraryParam } from './library'

export type Rect = {
  readonly top: number
  readonly bottom: number
  readonly width: number
  readonly height: number
}

export type ViewBounds = {
  readonly top: number
  readonly bottom: number
}

export interface SearchScope {
  readonly offered: boolean
  readonly library: number | undefined
  readonly placeholder: string
}

const BLOCKING_MODAL_SELECTOR =
  '[aria-modal="true"], dialog[open], [role="alertdialog"]'

/**
 * Whether any blocking modal dialog is open under `root`, so `/` yields to
 * active dialogs rather than opening search over them.
 */
export function hasBlockingModal(root: ParentNode): boolean {
  return root.querySelector(BLOCKING_MODAL_SELECTOR) !== null
}

/**
 * Whether a keydown should trigger the library search shortcut: an unmodified
 * `/` while no modal is open, no IME composition is running (including
 * Safari's post-composition keyCode 229 event), and focus is not in a
 * text-entry control.
 */
export function isSearchHotkey(
  event: Pick<
    KeyboardEvent,
    | 'key'
    | 'ctrlKey'
    | 'metaKey'
    | 'altKey'
    | 'isComposing'
    | 'defaultPrevented'
    | 'target'
  > & { readonly keyCode?: number },
  modalOpen: boolean,
): boolean {
  if (
    modalOpen ||
    event.defaultPrevented ||
    event.isComposing ||
    event.keyCode === 229 ||
    event.key !== '/' ||
    event.ctrlKey ||
    event.metaKey ||
    event.altKey
  ) {
    return false
  }
  return controlKind(event.target) !== 'text'
}

/**
 * Whether a keydown inside a search input is a non-composing Escape that
 * should blur the field (guarding Safari's post-composition keyCode 229).
 */
export function isEscapeBlur(
  event: Pick<KeyboardEvent, 'key' | 'isComposing'> & {
    readonly keyCode?: number
  },
): boolean {
  return event.key === 'Escape' && !event.isComposing && event.keyCode !== 229
}

/** Subpixel tolerance for fractional layout coordinates near container edges. */
const SUBPIXEL_TOLERANCE_PX = 1

/**
 * Whether a non-empty `rect` lies completely within `bounds`, tolerating 1 px
 * of subpixel rounding.
 */
export function isRectInView(rect: Rect, bounds: ViewBounds): boolean {
  if (rect.width <= 0 || rect.height <= 0) return false
  if (bounds.bottom <= bounds.top) return false
  return (
    rect.top >= bounds.top - SUBPIXEL_TOLERANCE_PX &&
    rect.bottom <= bounds.bottom + SUBPIXEL_TOLERANCE_PX
  )
}

/**
 * Whether `el` is fully visible in the active scroll viewport: below `topLine`
 * on phone layout (accounting for the sticky phone bar) or inside `<main>`
 * beside the sidebar on desktop.
 */
export function isSearchBoxVisible(
  el: Pick<HTMLElement, 'getBoundingClientRect'>,
  main: Pick<HTMLElement, 'getBoundingClientRect'> | null,
  topLine: number | null,
  viewportHeight: number,
): boolean {
  const rect = el.getBoundingClientRect()
  let bounds: ViewBounds
  if (topLine !== null) {
    bounds = { top: Math.max(0, topLine), bottom: viewportHeight }
  } else if (main !== null) {
    const mainRect = main.getBoundingClientRect()
    bounds = {
      top: Math.max(0, mainRect.top),
      bottom: Math.min(viewportHeight, mainRect.bottom),
    }
  } else {
    bounds = { top: 0, bottom: viewportHeight }
  }
  return isRectInView(rect, bounds)
}

/**
 * Top offset in pixels for a floating search bar on phone layout so it sits
 * one page-padding (`paddingTop`, 16px at default root font size) below any
 * visible portion of `.phone-bar`, matching `.page-head`'s resting top at
 * `scrollY = 0`; `undefined` on desktop where CSS aligns it to `<main>`'s
 * `1rem` top padding.
 */
export function floatingSearchTop(
  topLine: number | null,
  paddingTop = 16,
): number | undefined {
  if (topLine === null) return undefined
  return Math.ceil(Math.max(0, topLine)) + paddingTop
}

/**
 * Whether `.page-head` has reached (or is below) the floating search bar's
 * resting top edge, so docking the floating bar back inline happens in place
 * without a vertical jump.
 */
export function isHeadAtDock(
  head: Pick<HTMLElement, 'getBoundingClientRect'>,
  main: Pick<HTMLElement, 'getBoundingClientRect'> | null,
  topLine: number | null,
  viewportHeight: number,
  paddingTop = 16,
): boolean {
  const dockTop =
    topLine !== null
      ? Math.ceil(Math.max(0, topLine)) + paddingTop
      : (main !== null ? Math.max(0, main.getBoundingClientRect().top) : 0) +
        paddingTop
  const bottom =
    topLine !== null
      ? viewportHeight
      : main !== null
        ? Math.min(viewportHeight, main.getBoundingClientRect().bottom)
        : viewportHeight
  return isRectInView(head.getBoundingClientRect(), { top: dockTop, bottom })
}

/**
 * Whether `.page-head` sits at desktop `<main>`'s top dock line so pinning
 * `#library-search` in place before scrolling starts will neither shift it nor
 * cover an alert rendered above `.page-head`.
 */
export function isHeadPinnedAtTop(
  head: Pick<HTMLElement, 'getBoundingClientRect'>,
  main: Pick<HTMLElement, 'getBoundingClientRect' | 'scrollTop'> | null,
  topLine: number | null,
  desktopPaddingTop = 16,
): boolean {
  if (topLine !== null || main === null || main.scrollTop > 0) return false
  const headRect = head.getBoundingClientRect()
  if (headRect.width <= 0 || headRect.height <= 0) return false
  const dockTop =
    Math.max(0, main.getBoundingClientRect().top) + desktopPaddingTop
  return Math.abs(headRect.top - dockTop) <= SUBPIXEL_TOLERANCE_PX
}

const UNOFFERED_SCOPE: SearchScope = {
  offered: false,
  library: undefined,
  placeholder: 'Search every library',
}

/**
 * Search availability, library narrowing, and placeholder text for the current
 * location and account library status, matching `Library.tsx`'s unsearchable
 * states.
 */
export function searchScopeOf(
  search: string,
  status: LibraryStatus | undefined,
): SearchScope {
  if (status === undefined || status.libraries.length === 0) {
    return UNOFFERED_SCOPE
  }
  const params = new URLSearchParams(search)
  const library = libraryParam(params.get('library'))
  if (library === 'invalid') return UNOFFERED_SCOPE

  if (library !== undefined) {
    const entry = status.libraries.find((l) => l.id === library)
    if (entry === undefined) return UNOFFERED_SCOPE
    return {
      offered: true,
      library,
      placeholder: `Search ${entry.name}`,
    }
  }
  return {
    offered: true,
    library: undefined,
    placeholder: 'Search every library',
  }
}

/** Library search route for `query`, keeping `library` when scoped. */
export function librarySearchUrl(
  query: string,
  library: number | undefined,
): string {
  const params = new URLSearchParams()
  if (library !== undefined) params.set('library', String(library))
  if (query !== '') params.set('q', query)
  const search = params.toString()
  return search ? `/?${search}` : '/'
}
