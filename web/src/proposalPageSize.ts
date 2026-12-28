/**
 * How large the Proposals page draws page images: the align rows' paired pages
 * and the proposals' evidence pages, one choice for both. A preference about
 * the person, so it is kept in this browser through `prefs.ts`, as the theme
 * is (`theme.ts`).
 */
import { createContext, useContext } from 'react'
import { loadPrefs, savePrefs } from './prefs'

export type PageImageSize = 'small' | 'large'

/** The `prefs.ts` id, and so the `localStorage` key `taiyaku.prefs.proposalPages`. */
export const PAGE_IMAGE_SIZE_PREF_ID = 'proposalPages'

/** The stored size, or `small` for anything this version does not know. */
export function loadPageImageSize(): PageImageSize {
  const { size } = loadPrefs<{ size: unknown }>(PAGE_IMAGE_SIZE_PREF_ID, {
    size: 'small',
  })
  return size === 'large' ? 'large' : 'small'
}

export function savePageImageSize(size: PageImageSize): void {
  savePrefs(PAGE_IMAGE_SIZE_PREF_ID, { size })
}

/**
 * The size the Proposals page chose. `small` outside it, so a row drawn
 * anywhere else keeps the size its stylesheet gives it.
 */
export const PageImageSizeContext = createContext<PageImageSize>('small')

export const usePageImageSize = (): PageImageSize =>
  useContext(PageImageSizeContext)
