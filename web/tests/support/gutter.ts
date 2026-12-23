import { ON_MAC } from './platform'

/**
 * The width the document keeps beside it for its scrollbar in the phone
 * layout, where it is what scrolls: 0 where the system draws scrollbars over
 * the page, as macOS can. `browser-setup.ts` gives every other scroller its
 * 15 px there, `main` beside the sidebar among them; no style makes the
 * document keep any.
 */
export function documentGutter(): number {
  const root = document.documentElement
  const written = root.style.scrollbarGutter
  root.style.scrollbarGutter = 'stable'
  const gutter = window.innerWidth - root.getBoundingClientRect().width
  root.style.scrollbarGutter = written
  return gutter
}

/**
 * The window that leaves a page as much room as one `width` wide does where
 * the document's gutter is 15 px.
 */
export function besideGutter(width: number): number {
  return width >= 900 ? width : width - 15 + documentGutter()
}

/**
 * Whether to skip a case about the room the document keeps for its
 * scrollbar. Asked of macOS alone, so that anywhere else a document keeping
 * none fails the case rather than hiding it.
 */
export const DOCUMENT_BAR_LIES_OVER = ON_MAC && documentGutter() === 0

export const LIES_OVER =
  'this system draws the document’s scrollbar over the page'
